# Hermes Agent on the agents VM

[Hermes Agent](https://github.com/NousResearch/hermes-agent) (Nous Research) runs here as a
Docker container next to Claude Code, Vibe and Copilot (Jira APB-34). It talks to **Mistral**
through Mistral's OpenAI-compatible API, using an API key. Never Google OAuth and never the
Claude subscription login.

| | |
|---|---|
| Image | `nousresearch/hermes-agent:v0.23.6`, pinned by digest in `compose.yaml` |
| Main model | `mistral-large-4-0` (Mistral Large 4) |
| Side tasks | `mistral-small-2603` (Mistral Small 4): titles, context compression, approval checks |
| Memory | built-in only (`data/memories/MEMORY.md`, `USER.md`); Honcho deferred |
| Network | no published ports; no messaging gateway (APB-37); webhook adapter off |
| Headless runs | n8n starts predefined tasks over SSH through `agent-run` (APB-36), allowlisted toolsets only: [../agent-run/README.md](../agent-run/README.md) |
| Limits | `mem_limit: 2g`, `cpus: 2` |

## Files

| Path | What | In git |
|---|---|---|
| `compose.yaml` | the container | yes |
| `config.yaml` | Hermes config (provider, models, memory). Seeded once into `data/` | yes |
| `hermes` | wrapper, installed as `~/.local/bin/hermes` | yes |
| `.env.example` | variable names only | yes |
| `.env` | `MISTRAL_API_KEY=...`, mode 600 | **no** (gitignored) |
| `data/` | everything Hermes keeps: live `config.yaml`, `sessions/`, `memories/`, `skills/`, `logs/`, `state.db` | **no** (gitignored) |

Hermes's project context is `~/work/AGENTS.md`, the shared rules every agent in `~/work`
reads. Its source is [`../workspace/AGENTS.md`](../workspace/AGENTS.md); bootstrap installs it
with or without `--with-hermes`. It carries no agent identity: Hermes's own persona is
`data/SOUL.md`.

**agy fails with "Model unavailable" if a loaded AGENTS.md claims another agent's identity;
keep `~/work/AGENTS.md` neutral.**

The container sees only two host folders: `hermes/data` as `/opt/data`, and `~/work` as
`/work`. Never mount the Docker socket, `$HOME` or `~/.ssh` into it.

**File tool write root (APB-86):** `compose.yaml` sets `HERMES_WRITE_SAFE_ROOT=/work`
(overriding the image default `/opt/data`), so Hermes's `file` toolset (`write_file`, `patch`)
can write only inside `/work` and cannot touch `/opt/data` (`memories/`, `skills/`, `cron/`,
`kanban.db`, `.env`, `auth.json`). Hermes's own state writers (`state.db`, `memories/` via the
`memory` tool, `sessions/`, `logs/`, usage files) bypass that guard and keep writing `/opt/data`.
`file` reads outside `/work` (other than `.env` and credential stores) remain open — accepted
risk, mitigated for headless runs by `agent-run` forbidding `file`/`memory` on any task with
`web`, `search` or `input_from`.

**Users:** the image's entrypoint must start as root (s6-overlay); it then runs every Hermes
process as the `hermes` user with UID/GID 1000 (`PUID`/`PGID`), so `data/` and `~/work` stay
owned by `chris`. Don't add `user:` to `compose.yaml`; that breaks the entrypoint.

**Key:** compose passes `hermes/.env` to the container (`env_file`); `config.yaml` only names
the variable (`key_env: MISTRAL_API_KEY`). Hermes also writes a `data/.env` template; leave the
key out of it.

**Config:** `data/config.yaml` is the live copy. Hermes rewrites it itself (`/model` switches,
upgrade migrations, with backups in `data/backups/`), so bootstrap seeds it only when it is
missing. To apply a change from git, copy it over by hand and restart:
`install -m 600 config.yaml data/config.yaml && docker restart hermes`.

## Set up, start, stop

```bash
cd ~/src/agent-platform
./bootstrap.sh --with-hermes    # creates ~/work, hermes/data, hermes/.env (empty), wrapper, pulls image
# paste the key: see LOGINS.md (Hermes)
./bootstrap.sh --with-hermes    # starts the container once the key is set
```

Day to day (from `~/src/agent-platform/hermes`):

```bash
docker compose up -d            # start (it also restarts by itself, unless stopped)
docker compose stop             # stop, keep the container
docker compose down             # stop and remove the container (data/ stays)
docker compose ps
docker logs -f hermes           # or data/logs/
docker stats --no-stream hermes
```

## Use it

```bash
hermes                          # chat (TUI), starting in ~/work
hermes doctor                   # checks config, key, tools
hermes -z "hello"               # one-shot: answer and exit
```

`hermes` is the wrapper: `docker exec -it -w /work hermes hermes "$@"` with
`HERDR_AGENT=hermes` set, so a herdr pane running it is labelled `hermes` next to the other
agents.

**herdr limitation: visible, no working state (APB-83).** herdr sees only `docker exec`,
not the Hermes process inside the container, so the pane always reads `idle`, even while
Hermes is working (`herdr agent prompt --wait` returns `agent_prompt_stalled`). herdr gets live
state for Hermes from its `hermes` integration, a Hermes plugin that reports to the herdr
socket. That socket is **deliberately not mounted** into the container: anything that can
reach it can type into every herdr pane, host shells included, which would undo the
container's isolation. A host-side relay that passes only the state, with no socket in the
container, is APB-83. Until then, check `docker stats hermes` or the pane itself.

Inside the chat: `/model custom:mistral:<model>` switches model for the session,
`/usage` shows tokens and cost.

## Update

1. Read the release notes: <https://github.com/NousResearch/hermes-agent/releases>.
2. Get the new digest: `docker pull nousresearch/hermes-agent:<tag>` then
   `docker image inspect --format '{{index .RepoDigests 0}}' nousresearch/hermes-agent:<tag>`.
3. Change tag **and** digest in `compose.yaml`, on a branch, then:
   `docker compose up -d` (Hermes migrates `data/config.yaml` itself and keeps a backup).
4. `hermes doctor`, a test chat, then open the PR.

Roll back: put the old tag and digest back and `docker compose up -d`; if the config was
migrated, restore it from `data/backups/`.

After an update, check that it didn't add a new default plugin (`hermes plugins list`, or
`git diff --no-index config.yaml data/config.yaml`).

## n8n runs (agent-run, APB-36)

n8n on nucc does not call Hermes over HTTP. It connects over SSH with a key that can only run
`/usr/local/bin/agent-run`, which starts a predefined task (`agent-run/tasks/*.md`) with
`docker exec hermes hermes -z ... -t <toolsets>`, one run at a time. Tasks may use only the
`file`, `web`, `search`, `todo` and `memory` toolsets. Details: [../agent-run/README.md](../agent-run/README.md).
Don't restart the container while a run is going: the run is lost (`status` reports
`runner lost`).

## Webhook adapter (not enabled)

APB-36 chose SSH + `agent-run` instead (no port, no shared secret). Hermes can also take
events over HTTP; to switch it on later:

1. Add to `hermes/.env`: `WEBHOOK_ENABLED=true`, `WEBHOOK_PORT=8644` and a long random
   `WEBHOOK_SECRET=` (from Vaultwarden; never in git).
2. Publish the port in `compose.yaml` (`ports: ["127.0.0.1:8644:8644"]`, or the LAN address
   n8n will call; decide in APB-36), then `docker compose up -d`.
3. Check: `curl http://localhost:8644/health`.

Messaging platforms (Telegram etc.) are APB-37: none is configured, so `gateway run` connects
to nothing.

**Default plugin turned off:** on first start Hermes installs and enables the bundled
`hermes-mobile-app-connector` (a gateway platform: push relay plus paired phone apps).
That is gateway territory (APB-37), so `config.yaml` lists it under `plugins.disabled`.
`_default_plugins_installed` stops Hermes from installing it again. To turn it on later:
`hermes plugins enable hermes-mobile-app-connector`.

## Remove

```bash
cd ~/src/agent-platform/hermes
docker compose down
rm -rf data .env ~/.local/bin/hermes      # deletes sessions and memory
docker image rm nousresearch/hermes-agent:v0.23.6
```
