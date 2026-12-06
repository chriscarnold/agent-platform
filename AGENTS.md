# AGENTS.md: rules for agents working in this repo

Stub; extend as the platform grows.

- **No secrets, ever.** No tokens, API keys, passwords, OAuth files or healthchecks.io ping
  URLs in files, commits, PR text, issues or tool output. Use placeholders such as
  `<uuid-from-healthchecks.io>`. Run `scripts/leak-check.sh` before committing.
- **Install the hook:** `git config core.hooksPath scripts/hooks`. Don't bypass it with
  `--no-verify`.
- **Branch + PR only.** Never push to `main`; open a PR and wait for review.
- **bootstrap.sh stays idempotent.** Every step checks before acting; `--dry-run` must
  change nothing; pins live in the variables at the top. It never handles logins or secrets.
  Those belong in LOGINS.md as manual steps.
- **Shell style:** `set -euo pipefail`; download installers to a file before running them;
  must pass `shellcheck` (CI enforces it).
- **Scope:** this repo manages the agents VM only. Don't touch nucc, nucc-dev or Proxmox from
  here.
- **agy:** only run it where `grep -w pclmulqdq /proc/cpuinfo` finds the flag.
