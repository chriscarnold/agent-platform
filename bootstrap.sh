#!/usr/bin/env bash
# bootstrap.sh: rebuild the agents VM tooling on Debian 13 (trixie).
#
#   ./bootstrap.sh              install / fix whatever is missing or at the wrong version
#   ./bootstrap.sh --dry-run    only report what would change
#   ./bootstrap.sh --with-agy   also install the Antigravity CLI (needs CPU flag pclmulqdq)
#   ./bootstrap.sh --with-hermes  also set up Hermes Agent in Docker (hermes/README.md)
#
# Idempotent: safe to re-run. Each step checks first and skips when already right.
# Run as the normal user (not root); it uses sudo for system-wide parts.
# It never handles secrets or logins: see LOGINS.md for those.
set -euo pipefail

# ---------------------------------------------------------------------------
# Pinned versions. Bump here, re-run, commit.
# ---------------------------------------------------------------------------
NODE_VERSION="26.14.0"                    # nodejs.org tarball, Active LTS "Lithium" (EOL 2029-04-30)
NODE_SHA256="9d71dc178e15eb59247e7acfc863b1ad501d0c8feffbec81ff775d43cfb0e8f1"  # node-v26.14.0-linux-x64.tar.xz
# npm comes bundled with Node (26.14.0 ships npm 11.21.3). Debian's nodejs/npm packages are removed.
CLAUDE_VERSION="2.1.337"                  # minimum: Claude Code updates itself
UV_VERSION="0.11.26"
VIBE_VERSION="3.2.1"                      # PyPI mistral-vibe, installed with uv
VIBE_PYTHON="3.14.6"                      # uv-managed CPython (GIL build)
COPILOT_VERSION="1.0.121"                 # minimum: Copilot CLI can update itself
HERDR_VERSION="0.9.5"
HERDR_SHA256="14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d"  # herdr-linux-x86_64
GH_VERSION="2.106.1"                      # cli.github.com apt repo
PLAYWRIGHT_VERSION="1.65.2"               # npm, global; browsers follow this version
DOCKER_VERSION="5:29.10.1-1~debian.13~trixie"
CONTAINERD_VERSION="2.4.2-4~debian.13~trixie"
BUILDX_VERSION="0.39.1-1~debian.13~trixie"
COMPOSE_VERSION="5.8.1-1~debian.13~trixie"
DOCKER_DAEMON_JSON='{"dns": ["192.168.1.1", "1.1.1.1"]}'
# agy has no version pin: its installer always fetches the latest and it updates itself.

BASE_PACKAGES=(ca-certificates curl git xz-utils tmux shellcheck)  # tmux: fallback session manager next to herdr (APB-33); shellcheck: lint before commits

# ---------------------------------------------------------------------------
DRY_RUN=0
WITH_AGY=0
WITH_HERMES=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)  DRY_RUN=1 ;;
    --with-agy) WITH_AGY=1 ;;
    --with-hermes) WITH_HERMES=1 ;;
    -h|--help)  sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOCAL_BIN="$HOME/.local/bin"
export PATH="$LOCAL_BIN:$PATH"

CHANGES=()
WARNINGS=()

say()    { printf '%s\n' "$*"; }
ok()     { printf '  ok      %s\n' "$*"; }
change() { printf '  CHANGE  %s\n' "$*"; CHANGES+=("$*"); }
warn()   { printf '  WARN    %s\n' "$*"; WARNINGS+=("$*"); }
section(){ printf '\n== %s\n' "$*"; }

# run a mutating command, or only show it in dry-run mode
run() {
  if (( DRY_RUN )); then
    printf '          would run: %s\n' "$*"
  else
    "$@"
  fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# download to a file (never pipe straight into a shell)
fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }

# deb_version PACKAGE -> installed version, or empty
deb_version() {
  dpkg-query -W -f='${db:Status-Abbrev} ${Version}\n' "$1" 2>/dev/null | awk '$1=="ii" {print $2}'
}

# version_ge A B -> true if A >= B
version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]; }

APT_UPDATED=0
apt_update() {
  if (( ! APT_UPDATED )); then
    run sudo apt-get update -qq
    APT_UPDATED=1
  fi
}

# apt_pin "pkg=version" ... : install the packages whose installed version differs
apt_pin() {
  local want=() spec pkg ver have
  for spec in "$@"; do
    pkg=${spec%%=*}; ver=${spec#*=}
    have=$(deb_version "$pkg")
    if [[ "$have" == "$ver" ]]; then
      ok "$pkg $have"
    else
      change "$pkg ${have:-missing} -> $ver"
      want+=("$spec")
    fi
  done
  if (( ${#want[@]} )); then
    apt_update
    run sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --allow-downgrades "${want[@]}"
  fi
}

# install_root_file SRC DEST MODE : copy as root:root if content or mode differs; returns 0 if changed
install_root_file() {
  local src=$1 dest=$2 mode=$3
  if sudo test -f "$dest" && sudo cmp -s "$src" "$dest" &&
     [[ "$(sudo stat -c '%a %U:%G' "$dest")" == "$mode root:root" ]]; then
    ok "$dest"
    return 1
  fi
  change "install $dest"
  run sudo install -o root -g root -m "$mode" "$src" "$dest"
  return 0
}

# install_user_file SRC DEST MODE : copy as the current user if missing or different
install_user_file() {
  local src=$1 dest=$2 mode=$3
  if [[ -f "$dest" ]] && cmp -s "$src" "$dest" && [[ "$(stat -c '%a' "$dest")" == "$mode" ]]; then
    ok "$dest"
  else
    change "install $dest"
    run install -D -m "$mode" "$src" "$dest"
  fi
}

# ---------------------------------------------------------------------------
section "preflight"
if (( EUID == 0 )); then
  echo "Run as your normal user, not root (user tools go to ~/.local/bin)." >&2
  exit 1
fi
# shellcheck source=/dev/null
. /etc/os-release
if [[ "${ID:-}" != debian || "${VERSION_CODENAME:-}" != trixie ]]; then
  echo "Expected Debian 13 (trixie), found ${PRETTY_NAME:-unknown}." >&2
  exit 1
fi
if [[ "$(dpkg --print-architecture)" != amd64 ]]; then
  echo "Only amd64 is pinned here (herdr checksum, Docker repo line)." >&2
  exit 1
fi
sudo true   # prompts once if sudo needs a password (not -v: it ignores NOPASSWD rules when other rules exist)
ok "$PRETTY_NAME, user $USER, dry-run=$DRY_RUN, with-agy=$WITH_AGY, with-hermes=$WITH_HERMES"
if (( DRY_RUN )); then
  say "  (dry run: nothing will be changed)"
fi

# ---------------------------------------------------------------------------
section "base packages"
missing=()
for p in "${BASE_PACKAGES[@]}"; do
  if [[ -n "$(deb_version "$p")" ]]; then ok "$p"; else change "install $p"; missing+=("$p"); fi
done
if (( ${#missing[@]} )); then
  apt_update
  run sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
fi

if [[ ":$PATH:" == *":$LOCAL_BIN:"* ]] && grep -qs '\.local/bin' "$HOME/.profile"; then
  ok "$LOCAL_BIN is on PATH via $HOME/.profile"
else
  warn "$LOCAL_BIN is not set up in $HOME/.profile; log out and back in after the first run (Debian's default .profile adds it once the folder exists)"
fi

# ---------------------------------------------------------------------------
section "Node.js LTS + npm (nodejs.org tarball in /usr/local)"
# Debian's nodejs (20.x, past end of life) and npm: remove them, plus the node-* libraries
# that only they pulled in (autoremove candidates that appear because of this purge).
debian_node=()
for p in nodejs npm; do [[ -n "$(deb_version "$p")" ]] && debian_node+=("$p"); done
if (( ${#debian_node[@]} )); then
  change "remove Debian ${debian_node[*]} (Node $(deb_version nodejs)) and their orphaned libraries"
  if (( DRY_RUN )); then
    printf '          would run: sudo apt-get purge -y %s, then purge the orphans it leaves\n' "${debian_node[*]}"
  else
    orphans_before=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv/ {print $2}' | sort)
    sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq "${debian_node[@]}" >/dev/null
    orphans_after=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv/ {print $2}' | sort)
    mapfile -t new_orphans < <(comm -13 <(printf '%s\n' "$orphans_before") <(printf '%s\n' "$orphans_after") | sed '/^$/d')
    if (( ${#new_orphans[@]} )); then
      sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq "${new_orphans[@]}" >/dev/null
    fi
    hash -r
  fi
else
  ok "no Debian nodejs/npm packages"
fi

have=$(/usr/local/bin/node --version 2>/dev/null || true)
if [[ "$have" == "v$NODE_VERSION" ]]; then
  ok "node $have, npm $(/usr/local/bin/npm --version 2>/dev/null || echo '?')"
else
  change "node ${have:-missing} -> v$NODE_VERSION"
  node_tar="node-v$NODE_VERSION-linux-x64.tar.xz"
  if (( ! DRY_RUN )); then
    fetch "https://nodejs.org/dist/v$NODE_VERSION/$node_tar" "$TMP/$node_tar"
    if [[ "$(sha256sum "$TMP/$node_tar" | awk '{print $1}')" != "$NODE_SHA256" ]]; then
      echo "Node.js checksum mismatch, refusing to install" >&2
      exit 1
    fi
  fi
  # replace the bundled npm cleanly; globally installed packages (playwright) stay
  run sudo rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack
  run sudo tar -xJf "$TMP/$node_tar" -C /usr/local --strip-components=1 --no-same-owner \
      --exclude=CHANGELOG.md --exclude=LICENSE --exclude=README.md
  hash -r
fi

# ---------------------------------------------------------------------------
section "gh (GitHub CLI apt repo)"
fetch https://cli.github.com/packages/githubcli-archive-keyring.gpg "$TMP/gh.gpg"
if install_root_file "$TMP/gh.gpg" /etc/apt/keyrings/githubcli-archive-keyring.gpg 644; then APT_UPDATED=0; fi
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\n' > "$TMP/github-cli.list"
if install_root_file "$TMP/github-cli.list" /etc/apt/sources.list.d/github-cli.list 644; then APT_UPDATED=0; fi
apt_pin "gh=$GH_VERSION"

# ---------------------------------------------------------------------------
section "Docker (docker.com apt repo)"
fetch https://download.docker.com/linux/debian/gpg "$TMP/docker.asc"
if install_root_file "$TMP/docker.asc" /etc/apt/keyrings/docker.asc 644; then APT_UPDATED=0; fi
cat > "$TMP/docker.sources" <<'EOF'
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: amd64
Signed-By: /etc/apt/keyrings/docker.asc
EOF
if install_root_file "$TMP/docker.sources" /etc/apt/sources.list.d/docker.sources 644; then APT_UPDATED=0; fi
apt_pin "docker-ce=$DOCKER_VERSION" "docker-ce-cli=$DOCKER_VERSION" \
        "docker-ce-rootless-extras=$DOCKER_VERSION" "containerd.io=$CONTAINERD_VERSION" \
        "docker-buildx-plugin=$BUILDX_VERSION" "docker-compose-plugin=$COMPOSE_VERSION"

sudo mkdir -p /etc/docker
printf '%s\n' "$DOCKER_DAEMON_JSON" > "$TMP/daemon.json"
# compare ignoring a missing trailing newline in the existing file
if sudo test -f /etc/docker/daemon.json &&
   [[ "$(sudo cat /etc/docker/daemon.json)" == "$DOCKER_DAEMON_JSON" ]]; then
  ok "/etc/docker/daemon.json (DNS pin)"
else
  change "write /etc/docker/daemon.json (DNS pin) and restart docker"
  run sudo install -o root -g root -m 644 "$TMP/daemon.json" /etc/docker/daemon.json
  run sudo systemctl restart docker
fi

if systemctl is-enabled --quiet docker 2>/dev/null; then
  ok "docker.service enabled"
else
  change "enable docker.service"
  run sudo systemctl enable --now docker
fi

if [[ " $(id -nG "$USER") " == *" docker "* ]]; then
  ok "$USER is in the docker group"
else
  change "add $USER to the docker group (log out and in afterwards)"
  run sudo usermod -aG docker "$USER"
fi

# ---------------------------------------------------------------------------
section "Claude Code (native installer)"
have=$(claude --version 2>/dev/null | awk '{print $1}' || true)
if [[ -n "$have" ]] && version_ge "$have" "$CLAUDE_VERSION"; then
  ok "claude $have (pin >= $CLAUDE_VERSION)"
else
  change "claude ${have:-missing} -> $CLAUDE_VERSION"
  fetch https://claude.ai/install.sh "$TMP/claude-install.sh"
  run bash "$TMP/claude-install.sh" "$CLAUDE_VERSION"
fi

# ---------------------------------------------------------------------------
section "uv + Vibe CLI (Mistral)"
have=$(uv --version 2>/dev/null | awk '{print $2}' || true)
if [[ "$have" == "$UV_VERSION" ]]; then
  ok "uv $have"
else
  change "uv ${have:-missing} -> $UV_VERSION"
  fetch "https://astral.sh/uv/$UV_VERSION/install.sh" "$TMP/uv-install.sh"
  run env UV_NO_MODIFY_PATH=1 sh "$TMP/uv-install.sh"
fi

if (( DRY_RUN )) && ! command -v uv >/dev/null; then
  change "Vibe $VIBE_VERSION (after uv is installed)"
else
  if uv python find "cpython-$VIBE_PYTHON" >/dev/null 2>&1; then
    ok "uv python cpython-$VIBE_PYTHON"
  else
    change "uv python install cpython-$VIBE_PYTHON"
    run uv python install "cpython-$VIBE_PYTHON"
  fi
  have=$(uv tool list 2>/dev/null | awk '$1=="mistral-vibe" {sub(/^v/, "", $2); print $2}' || true)
  if [[ "$have" == "$VIBE_VERSION" ]]; then
    ok "mistral-vibe $have"
  else
    change "mistral-vibe ${have:-missing} -> $VIBE_VERSION"
    run uv tool install --force --python "cpython-$VIBE_PYTHON+gil" "mistral-vibe==$VIBE_VERSION"
  fi
fi

# ---------------------------------------------------------------------------
section "GitHub Copilot CLI"
have=$(copilot --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)
if [[ -n "$have" ]] && version_ge "$have" "$COPILOT_VERSION"; then
  ok "copilot $have (pin >= $COPILOT_VERSION)"
else
  change "copilot ${have:-missing} -> $COPILOT_VERSION"
  fetch https://gh.io/copilot-install "$TMP/copilot-install.sh"
  run env VERSION="v$COPILOT_VERSION" PREFIX="$HOME/.local" bash "$TMP/copilot-install.sh" </dev/null
fi

# ---------------------------------------------------------------------------
section "herdr"
have=$(herdr --version 2>/dev/null | awk '{print $2}' || true)
if [[ "$have" == "$HERDR_VERSION" ]]; then
  ok "herdr $have"
else
  change "herdr ${have:-missing} -> $HERDR_VERSION"
  if (( ! DRY_RUN )); then
    fetch "https://github.com/herdrdev/herdr/releases/download/v$HERDR_VERSION/herdr-linux-x86_64" "$TMP/herdr"
    if [[ "$(sha256sum "$TMP/herdr" | awk '{print $1}')" != "$HERDR_SHA256" ]]; then
      echo "herdr checksum mismatch, refusing to install" >&2
      exit 1
    fi
  fi
  run install -D -m 755 "$TMP/herdr" "$LOCAL_BIN/herdr"
fi

# ---------------------------------------------------------------------------
section "Playwright + browsers"
have=$(playwright --version 2>/dev/null | awk '{print $2}' || true)
if [[ "$have" == "$PLAYWRIGHT_VERSION" ]]; then
  ok "playwright $have (global npm)"
else
  change "playwright ${have:-missing} -> $PLAYWRIGHT_VERSION"
  run sudo npm install -g --no-fund --no-audit "playwright@$PLAYWRIGHT_VERSION"
fi

if (( DRY_RUN )) && [[ "$have" != "$PLAYWRIGHT_VERSION" ]]; then
  change "Playwright browsers + system deps (after playwright is installed)"
else
  deps_report=$(playwright install-deps --dry-run 2>/dev/null || true)
  if [[ "$deps_report" == *"All system dependencies are installed"* ]]; then
    ok "browser system dependencies"
  else
    change "install browser system dependencies (apt)"
    run sudo env "PATH=$PATH" playwright install-deps
  fi
  missing_browsers=()
  while read -r dir; do
    if [[ -f "$dir/INSTALLATION_COMPLETE" ]]; then
      ok "browser $(basename "$dir")"
    else
      missing_browsers+=("$(basename "$dir")")
    fi
  done < <(playwright install --dry-run 2>/dev/null | awk '/Install location:/ {print $3}')
  if (( ${#missing_browsers[@]} )); then
    change "download browsers: ${missing_browsers[*]}"
    run playwright install
  fi
fi

# ---------------------------------------------------------------------------
section "Gemini CLI (dropped)"
if npm ls -g --depth=0 @google/gemini-cli >/dev/null 2>&1; then
  change "uninstall @google/gemini-cli (keeps ~/.gemini, which agy also uses)"
  run sudo npm uninstall -g @google/gemini-cli
else
  ok "Gemini CLI not installed"
fi

# ---------------------------------------------------------------------------
section "shared workspace (~/work)"
# workspace/AGENTS.md is read by every agent started in ~/work, so it stays neutral:
# no agent identity in it (agy fails with "Model unavailable" otherwise). See workspace/AGENTS.md.
WORK_DIR="$HOME/work"
if [[ -d "$WORK_DIR" ]]; then ok "$WORK_DIR/"; else change "mkdir $WORK_DIR"; run mkdir -p "$WORK_DIR"; fi
install_user_file "$REPO_DIR/workspace/AGENTS.md" "$WORK_DIR/AGENTS.md" 644

# ---------------------------------------------------------------------------
section "Antigravity CLI (agy, optional)"
if (( WITH_AGY )); then
  if ! grep -qw pclmulqdq /proc/cpuinfo; then
    warn "CPU lacks pclmulqdq: set the Proxmox CPU type to \"host\" first; agy skipped"
  elif [[ -x "$LOCAL_BIN/agy" ]]; then
    ok "agy present ($("$LOCAL_BIN/agy" --version 2>/dev/null || echo '?'); it updates itself)"
  else
    change "install agy (latest; not pinnable)"
    fetch https://antigravity.google/cli/install.sh "$TMP/agy-install.sh"
    run bash "$TMP/agy-install.sh"
  fi
else
  if [[ -x "$LOCAL_BIN/agy" ]]; then
    ok "agy present but not managed (use --with-agy)"
  else
    ok "skipped (use --with-agy)"
  fi
fi

# ---------------------------------------------------------------------------
section "Hermes Agent (optional, Docker)"
# Everything Hermes needs lives in $REPO_DIR/hermes; see hermes/README.md.
# Never reads or prints the API key: it only checks that the variable has a value.
HERMES_DIR="$REPO_DIR/hermes"
if (( WITH_HERMES )); then
  # ~/work and its AGENTS.md come from the "shared workspace" section above
  d="$HERMES_DIR/data"
  if [[ -d "$d" ]]; then ok "$d/"; else change "mkdir $d"; run mkdir -p "$d"; fi
  install_user_file "$HERMES_DIR/hermes" "$LOCAL_BIN/hermes" 755

  # config.yaml: seed once; Hermes owns the live copy after that (model switches, migrations)
  if [[ -f "$HERMES_DIR/data/config.yaml" ]]; then
    if cmp -s "$HERMES_DIR/config.yaml" "$HERMES_DIR/data/config.yaml"; then
      ok "hermes/data/config.yaml (= hermes/config.yaml)"
    else
      ok "hermes/data/config.yaml (Hermes-managed, differs from hermes/config.yaml; not overwritten)"
    fi
  else
    change "seed hermes/data/config.yaml from hermes/config.yaml"
    run install -m 600 "$HERMES_DIR/config.yaml" "$HERMES_DIR/data/config.yaml"
  fi

  # hermes/.env: created empty (mode 600) from the example; the key is pasted by hand (LOGINS.md)
  key_set=0
  if [[ -f "$HERMES_DIR/.env" ]]; then
    if [[ "$(stat -c '%a' "$HERMES_DIR/.env")" == 600 ]]; then
      ok "hermes/.env (600)"
    else
      change "chmod 600 hermes/.env"
      run chmod 600 "$HERMES_DIR/.env"
    fi
    grep -q '^MISTRAL_API_KEY=[^[:space:]]' "$HERMES_DIR/.env" && key_set=1   # leak-check: allow (pattern, not a key)
  else
    change "create hermes/.env (600, empty key) from hermes/.env.example"
    run install -m 600 "$HERMES_DIR/.env.example" "$HERMES_DIR/.env"
  fi

  if ! command -v docker >/dev/null; then
    warn "docker missing: Hermes container not set up"
  elif ! docker info >/dev/null 2>&1; then
    warn "docker not usable as $USER yet (log out and in for the docker group), then re-run --with-hermes"
  else
    image=$(awk '$1 == "image:" {print $2; exit}' "$HERMES_DIR/compose.yaml")
    if docker image inspect "${image%%:*}@${image#*@}" >/dev/null 2>&1; then   # repo@sha256:...
      ok "image ${image%%@*} (digest pinned)"
    else
      change "pull ${image%%@*}"
      run docker compose --project-directory "$HERMES_DIR" pull -q
    fi
    if (( ! key_set )); then
      warn "MISTRAL_API_KEY empty in $HERMES_DIR/.env: paste it (LOGINS.md, Hermes), then re-run --with-hermes to start Hermes"
    else
      cfg_want=$(docker compose --project-directory "$HERMES_DIR" config --hash hermes 2>/dev/null | awk '{print $2}')
      cfg_have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}} {{.State.Running}}' hermes 2>/dev/null || true)
      if [[ -n "$cfg_want" && "$cfg_have" == "$cfg_want true" ]]; then
        ok "hermes container running (config current)"
      else
        change "docker compose up -d (hermes)"
        run docker compose --project-directory "$HERMES_DIR" up -d
      fi
    fi
  fi
else
  if docker inspect hermes >/dev/null 2>&1; then
    ok "hermes container present but not managed (use --with-hermes)"
  else
    ok "skipped (use --with-hermes)"
  fi
fi

# ---------------------------------------------------------------------------
section "agent-run (n8n entry point over SSH, APB-36)"
# Script and task files are root-owned so nothing running as chris (or Hermes in /work)
# can change what n8n is allowed to start. Runs go to ~/runs. See agent-run/README.md.
AR_DIR="$REPO_DIR/agent-run"
AR_TASKS=/usr/local/share/agent-run/tasks
AR_KEY_PREFIX='restrict,command="/usr/local/bin/agent-run",from="192.168.1.143" ssh-ed25519 '
if (( WITH_HERMES )); then
  install_root_file "$AR_DIR/agent-run" /usr/local/bin/agent-run 755 || true
  if sudo test -d "$AR_TASKS"; then
    ok "$AR_TASKS/"
  else
    change "mkdir $AR_TASKS"
    run sudo install -d -o root -g root -m 755 /usr/local/share/agent-run "$AR_TASKS"
  fi
  for f in "$AR_DIR"/tasks/*.md; do
    install_root_file "$f" "$AR_TASKS/$(basename "$f")" 644 || true
  done
  for f in "$AR_TASKS"/*.md; do
    if [[ -e "$f" && ! -e "$AR_DIR/tasks/$(basename "$f")" ]]; then
      warn "$f is not in the repo (remove it, or add it to agent-run/tasks/)"
    fi
  done
  if [[ -d "$HOME/runs" ]]; then ok "$HOME/runs/"; else change "mkdir ~/runs"; run install -d -m 700 "$HOME/runs"; fi
  # The key line is checked, never written: it is added by hand (LOGINS.md, agent-run).
  ak="$HOME/.ssh/authorized_keys"
  n_ok=$(grep -c -F "$AR_KEY_PREFIX" "$ak" 2>/dev/null || true)
  n_tag=$(grep -c 'n8n-agents' "$ak" 2>/dev/null || true)
  if (( n_ok == 1 && n_tag == 1 )); then
    ok "n8n key in authorized_keys (restricted to agent-run, from nucc only)"
  elif (( n_tag > n_ok )); then
    warn "an n8n-agents key in $ak lacks the exact restrict/command/from options: fix it now (LOGINS.md)"
  else
    warn "n8n key missing from $ak (LOGINS.md, agent-run)"
  fi
else
  ok "skipped (use --with-hermes)"
fi

# ---------------------------------------------------------------------------
section "agents-health heartbeat"
units_changed=0
install_root_file "$REPO_DIR/health/agents-health.sh" /usr/local/sbin/agents-health.sh 755 || true
for u in agents-health.service agents-health.timer; do
  if install_root_file "$REPO_DIR/health/$u" "/etc/systemd/system/$u" 644; then units_changed=1; fi
done
if (( units_changed )); then
  run sudo systemctl daemon-reload
fi

ENV_FILE=/etc/agents-health.env
if sudo test -f "$ENV_FILE"; then
  perms=$(sudo stat -c '%a %U:%G' "$ENV_FILE")
  [[ "$perms" == "600 root:root" ]] || warn "$ENV_FILE is $perms; should be 600 root:root"
  sudo grep -q '^HC_URL=https://' "$ENV_FILE" || warn "$ENV_FILE has no line starting with HC_URL=https://"
  if systemctl is-enabled --quiet agents-health.timer 2>/dev/null; then
    ok "agents-health.timer enabled"
    if (( units_changed )); then
      # a running timer keeps its old schedule until restarted
      change "restart agents-health.timer (unit changed)"
      run sudo systemctl restart agents-health.timer
    fi
  else
    change "enable agents-health.timer"
    run sudo systemctl enable --now agents-health.timer
  fi
else
  warn "$ENV_FILE missing: timer NOT enabled. Jon: create the healthchecks.io check, then see LOGINS.md (agents-health) and re-run"
fi

# ---------------------------------------------------------------------------
section "summary"
if (( ${#CHANGES[@]} == 0 )); then
  say "nothing to change"
else
  if (( DRY_RUN )); then
    say "${#CHANGES[@]} change(s) would be made:"
  else
    say "${#CHANGES[@]} change(s) made:"
  fi
  printf '  - %s\n' "${CHANGES[@]}"
fi
if (( ${#WARNINGS[@]} )); then
  say "${#WARNINGS[@]} warning(s):"
  printf '  - %s\n' "${WARNINGS[@]}"
fi
say "Logins and secrets are manual: see LOGINS.md."
