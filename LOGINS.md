# LOGINS.md: manual steps after bootstrap

`bootstrap.sh` never logs in to anything and never writes a secret. Do these by hand, as
`chris`, after it has run. **Never paste a token, key or ping URL into this repo, a commit, a
PR, a Jira ticket or a chat with an agent.**

Device-code logins: the CLI prints a URL and a short code; Jon opens the URL on his phone,
checks the code matches, and approves.

- [ ] **Claude Code**: run `claude`, choose the subscription login, approve the device code
      on the phone. Check: `claude` starts without asking again.
- [ ] **Vibe (Mistral)**: run `vibe`, follow the login / API-key prompt (device code where
      offered). Check: `vibe` reaches its prompt. Hermes will also use Mistral.
- [ ] **GitHub Copilot CLI**: run `copilot`, then `/login`, approve the device code on the
      phone with an account that has a Copilot subscription. Check: `copilot` reaches its prompt.
- [ ] **gh**: use the **fine-grained** personal access token from Vaultwarden, scoped to
      the specific repos this VM needs (at least `chriscarnold/agent-platform`), not a classic
      token and not the `gh auth login` OAuth login (which reaches every repo).
      ```bash
      gh auth login --with-token     # paste the token at the prompt, then Ctrl-D
      gh auth status                 # check: logged in, token type fine-grained
      ```
      If an OAuth login was used to clone the repo during the rebuild, run `gh auth logout`
      first.
- [ ] **agy** (only if installed with `--with-agy`, and only if `grep -w pclmulqdq
      /proc/cpuinfo` finds the flag): run `agy`, sign in with the Google account.
      Its login is stored in `~/.gemini/antigravity-cli/`.
- [ ] **agents-health (healthchecks.io)**:
      1. In healthchecks.io, create the check **agents-health**: period 1 hour,
         grace 2 hours, notification integration on. (The timer pings hourly;
         a detected problem alerts on the next run, a silent VM after about 3 hours.)
      2. Copy its ping URL, then on the VM:
         ```bash
         sudo install -o root -g root -m 600 /dev/null /etc/agents-health.env
         sudoedit /etc/agents-health.env    # one line: HC_URL=<the ping URL>
         ```
         The line must start with `HC_URL=` (no `export`, no spaces).
      3. Test, then enable:
         ```bash
         sudo DRY_RUN=1 /usr/local/sbin/agents-health.sh   # prints, does not ping
         sudo /usr/local/sbin/agents-health.sh             # real ping, check goes green
         ./bootstrap.sh                                     # enables agents-health.timer
         systemctl list-timers 'agents-health*'
         ```
- [ ] **Hermes (Mistral API key)**, only if set up with `--with-hermes`:
      1. In the Mistral console (La Plateforme), use or create an API key for Hermes; it is
         stored in Vaultwarden.
      2. Paste it into **`~/src/agent-platform/hermes/.env`** with an editor (not on a command
         line, so it stays out of shell history):
         ```bash
         nano ~/src/agent-platform/hermes/.env    # line: MISTRAL_API_KEY=<the key>
         ```
         The file is mode 600 and gitignored. No quotes, no spaces, no `export`.
      3. Start and check:
         ```bash
         ./bootstrap.sh --with-hermes      # starts the container now that the key is set
         hermes doctor                     # no "MISTRAL_API_KEY ... not set" error
         hermes -z "Say hello in five words."
         ```
      Never use Google OAuth or the Claude subscription login in Hermes.
- [ ] **agent-run (n8n SSH key)**, only with `--with-hermes` (details: agent-run/README.md):
      1. n8n's SSH credential doesn't generate keys, so make the pair on the laptop:
         ```bash
         ssh-keygen -t ed25519 -N '' -C n8n-agents -f ./n8n-agents
         ```
         Paste the **private** key (`n8n-agents`) into the n8n SSH credential (Private Key).
         Save it in Vaultwarden as an **SSH key** item, not a password field, so the line
         breaks survive. Then delete the local private key: `shred -u ./n8n-agents`.
         The public key (`n8n-agents.pub`) goes into `authorized_keys` in step 2.
      2. Add one line to `~/.ssh/authorized_keys` with an editor, options exactly as shown:
         ```
         restrict,command="/usr/local/bin/agent-run",from="192.168.1.143" ssh-ed25519 <public-key> n8n-agents
         ```
      3. Check: `./bootstrap.sh --with-hermes` prints `ok n8n key in authorized_keys`, and an
         n8n SSH node with command `ping` returns `{"ok":true,"host":"agents"}`.
