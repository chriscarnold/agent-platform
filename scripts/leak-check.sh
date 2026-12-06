#!/usr/bin/env bash
# Leak check (copied from chriscarnold/knowledge; adds the healthchecks.io ping URL pattern).
# Scans every file git would commit (tracked + untracked, not ignored) for
# things that look like secrets. Prints only file, line and the kind of match,
# never the matched text, so running it cannot itself leak a secret.
#
#   scripts/leak-check.sh            # whole working tree
#   scripts/leak-check.sh --staged   # staged versions only (pre-commit hook)
#
# Exit 0 = clean, 1 = possible secret found.
# To accept a false positive, put "leak-check: allow" on the same line.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

# name|extended regex
PATTERNS=(
  'private key|-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'GitHub token|(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}'
  'Anthropic key|sk-ant-[A-Za-z0-9_-]{20,}'
  'OpenAI/OpenRouter key|sk-(proj-|or-v1-)?[A-Za-z0-9_-]{32,}'
  'Google API key|AIza[0-9A-Za-z_-]{35}'
  'AWS access key|AKIA[0-9A-Z]{16}'
  'Slack token|xox[abprs]-[A-Za-z0-9-]{10,}'
  'Tailscale key|tskey-[a-z]+-[A-Za-z0-9-]{10,}'
  'Telegram bot token|[0-9]{8,10}:AA[A-Za-z0-9_-]{33}'
  'JWT|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
  'URL with password|[a-z]+://[^/@[:space:]:]+:[^/@[:space:]]{3,}@'
  'LiveSync setup URI|obsidian://setuplivesync'
  'healthchecks.io ping URL|hc-ping\.com/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[A-Za-z0-9_-]{22}/)'
  'secret assignment|(^|[^A-Za-z])[A-Za-z_]*(PASS|PASSWD|PASSWORD|TOKEN|SECRET|API_?KEY|PASSPHRASE)[A-Za-z_]*[[:space:]]*[:=][[:space:]]*["'"'"']?[^[:space:]"'"'"'<$]{8,}'
)

staged=0
[[ "${1:-}" == "--staged" ]] && staged=1

if (( staged )); then
  mapfile -d '' files < <(git diff --cached --name-only --diff-filter=ACMR -z)
else
  mapfile -d '' files < <(git ls-files -z --cached --others --exclude-standard)
fi

found=0
for f in "${files[@]}"; do
  [[ -z "$f" || "$f" == "scripts/leak-check.sh" ]] && continue
  # skip binary (and empty) files; checked on the raw bytes first, because $(...) drops NULs
  if (( staged )); then
    grep -qI '' < <(git show ":$f" 2>/dev/null) || continue
    content=$(git show ":$f" 2>/dev/null) || continue
  else
    [[ -f "$f" ]] || continue
    grep -qI '' "$f" || continue
    content=$(<"$f")
  fi
  for p in "${PATTERNS[@]}"; do
    name=${p%%|*}; re=${p#*|}
    while IFS=: read -r line _; do
      [[ -z "$line" ]] && continue
      echo "LEAK? $f:$line  ($name)"
      found=1
    done < <(printf '%s\n' "$content" | grep -nIE -i -e "$re" | grep -v 'leak-check: allow' | cut -d: -f1 | sed 's/$/:/' || true)
  done
done

if (( found )); then
  echo "leak-check: possible secrets found (values not shown). Fix, or add 'leak-check: allow' to a false-positive line." >&2
  exit 1
fi
echo "leak-check: clean (${#files[@]} files)"
