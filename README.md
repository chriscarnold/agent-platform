# agent-platform

Rebuilds the **agents** VM (Debian 13, `agents.lan`): the coding-agent tooling and the
`agents-health` heartbeat. Part of the Agent Platform roadmap (Jira APB-33 tooling, APB-78).

What `bootstrap.sh` installs, at pinned versions (variables at the top of the script):

| Tool | How |
|---|---|
| tmux | Debian apt (fallback next to herdr) |
| Node.js 26 LTS + npm | official nodejs.org tarball into `/usr/local`, SHA-256 checked; removes Debian's `nodejs`/`npm` (Node 20, past end of life) |
| Claude Code | native installer (`claude.ai/install.sh <version>`), minimum version: it updates itself |
| uv + Vibe CLI (Mistral) | Astral installer for uv; `uv tool install mistral-vibe==<version>` on uv's CPython 3.14 |
| GitHub Copilot CLI | `gh.io/copilot-install` with `VERSION=`, minimum version: it can update itself |
| herdr | GitHub release binary, SHA-256 checked |
| gh | `cli.github.com` apt repo |
| Playwright + Chromium, Firefox, WebKit | global npm, `playwright install-deps`, `playwright install` |
| Docker Engine + buildx + compose | `download.docker.com` apt repo, DNS pin in `/etc/docker/daemon.json` |
| agents-health | script in `/usr/local/sbin`, systemd service + hourly timer |
| `~/work/AGENTS.md` | always; copied from [workspace/AGENTS.md](workspace/AGENTS.md). Shared rules for every agent started in `~/work`; no agent identity in it (agy fails with "Model unavailable" otherwise) |
| Antigravity CLI (`agy`) | optional, `--with-agy`; latest only; needs CPU flag `pclmulqdq` (Proxmox CPU type `host`) |
| Hermes Agent (Mistral) | optional, `--with-hermes`; Docker image pinned by digest, `hermes` wrapper; see [hermes/README.md](hermes/README.md) |
| agent-run (n8n → Hermes) | with `--with-hermes`; `/usr/local/bin/agent-run` (SSH forced command for the n8n key) and root-owned task files in `/usr/local/share/agent-run/tasks/`; runs in `~/runs`; `start <task> --from <run_id>` hands one run's result to the next (APB-84). See [agent-run/README.md](agent-run/README.md) |

Gemini CLI is dropped (no paid API key); bootstrap removes it if present but leaves `~/.gemini`,
which `agy` also uses. Hermes uses Mistral (API key, never Google or Claude OAuth).

`bootstrap.sh` never handles secrets or logins. Those are manual: [LOGINS.md](LOGINS.md).

## Usage

```bash
./bootstrap.sh --dry-run     # show what would change
./bootstrap.sh               # apply
./bootstrap.sh --with-agy    # also install agy
./bootstrap.sh --with-hermes # also set up Hermes (Docker); flags combine
```

Re-running is safe: every step checks first and prints `ok` or `CHANGE`. A run on a VM that
is already right ends with `nothing to change`.

## Rebuild the VM

1. **Proxmox:** full-clone template 104 to a new VM. If you want `agy`, set CPU type to `host`.
   Boot it, set the hostname (`sudo hostnamectl set-hostname agents`), give it its IP / DHCP
   reservation.
2. **Clone this repo** (needs a GitHub login that can read it; see LOGINS.md, step "gh"):
   ```bash
   sudo apt-get update && sudo apt-get install -y git gh
   gh auth login        # temporary, or use the fine-grained token from LOGINS.md
   mkdir -p ~/src && cd ~/src && gh repo clone chriscarnold/agent-platform
   cd agent-platform && git config core.hooksPath scripts/hooks
   ```
   (Debian's own `gh` is older; bootstrap replaces it with the pinned one from GitHub's repo.)
3. **Bootstrap:**
   ```bash
   ./bootstrap.sh --dry-run
   ./bootstrap.sh            # add --with-agy if wanted
   ```
   Log out and back in afterwards (docker group, `~/.local/bin` on PATH).
4. **Logins and the heartbeat:** work through [LOGINS.md](LOGINS.md), then re-run
   `./bootstrap.sh`; it enables the `agents-health` timer once `/etc/agents-health.env` exists.

## Testing a rebuild later (not done yet)

Exact steps to prove the repo can rebuild the VM, without touching the live `agents` VM:

1. In Proxmox: **clone template 104** to a new VM, e.g. VMID 9118, name `agents-test`,
   full clone, CPU type `host`, same disk size (60 GB). Do not reuse 192.168.1.118.
2. Boot it, log in as `chris`, `sudo hostnamectl set-hostname agents-test`.
3. Clone the repo as in step 2 above, then check out the branch or tag under test:
   `git checkout <branch-or-tag>`.
4. `./bootstrap.sh --dry-run`: expect every tool listed as `CHANGE` (fresh template).
5. `./bootstrap.sh --with-agy`: expect it to finish with a list of changes and one warning
   (`/etc/agents-health.env missing`).
6. Log out and in, then check versions match the pins:
   ```bash
   node --version; npm --version; claude --version; vibe --version; uv --version; copilot --version
   herdr --version; gh --version; playwright --version; docker --version; agy --version
   ls ~/.cache/ms-playwright; cat /etc/docker/daemon.json
   docker run --rm hello-world
   ```
7. **Run `./bootstrap.sh` again: it must end with `nothing to change`** (plus the env-file
   warning). This is the idempotency test.
8. Heartbeat without touching the real check: `sudo DRY_RUN=1 /usr/local/sbin/agents-health.sh`
   should print `would ping: ok`; `sudo DRY_RUN=1 DISK_MAX=0 /usr/local/sbin/agents-health.sh`
   should print `would ping: fail`. Do not copy the real `/etc/agents-health.env` to the test
   VM (it would ping the live check); create a separate healthchecks.io check if you want a
   live test.
9. Record the results in APB-78, then destroy the test VM.

## agents-health

Same design as `nucc-health` on nucc, written fresh. Every hour (plus a random 0–5 min delay,
and 5 min after boot) the timer runs
`/usr/local/sbin/agents-health.sh`, which checks:

- disk and inode use > 85 % on `/` and `/var/lib/docker`
- available RAM < 10 %
- swap use > 50 % (skipped if there is no swap)
- 5-minute load > 2 × CPU cores
- `docker.service` active; no container `unhealthy` or `restarting`

All OK: it pings the healthchecks.io URL. Any problem: it pings `<URL>/fail` with a short
reason in the body (no secrets).

**Check timing:** the healthchecks.io check `agents-health` uses **period 1 hour, grace 2 hours**
(chosen 2026-12-06), matching the hourly timer (`OnCalendar=hourly`, `RandomizedDelaySec=5min`,
`OnBootSec=5min`). A problem the script detects alerts on the next run, so within about an hour
(the `/fail` ping). If the VM, the timer or the network stops altogether, the check goes down
about 3 hours after the last ping. Thresholds are environment variables (`DISK_MAX`,
`INODE_MAX`, `MEM_AVAIL_MIN`, `SWAP_MAX`, `LOAD_FACTOR`, `HEALTH_PATHS`, `CHECK_DOCKER`); set
them with `sudo systemctl edit agents-health.service`. `DRY_RUN=1` prints the result without
pinging. The URL is read from `/etc/agents-health.env` (root:root, 600, line `HC_URL=...`),
never from this repo.

```bash
sudo DRY_RUN=1 /usr/local/sbin/agents-health.sh
systemctl list-timers 'agents-health*'
journalctl -u agents-health.service -n 20
```

## Repo hygiene

- `scripts/leak-check.sh` scans for secrets (from `chriscarnold/knowledge`, plus a pattern for
  healthchecks.io ping URLs). It prints file and line, never the matched text.
- `git config core.hooksPath scripts/hooks` runs it on every commit.
- CI (`.github/workflows/ci.yml`) runs shellcheck on every `.sh` file and the leak check.
- `scripts/test-agent-run.sh` tests `agent-run` locally (fake Docker and Hermes; no SSH).
- Changes go through a PR; nothing lands on `main` without review.
