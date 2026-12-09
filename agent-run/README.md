# agent-run: headless Hermes runs started by n8n (APB-36)

`agent-run` lets the n8n on nucc start a **predefined** Hermes task on the agents VM, poll
it and fetch the answer. n8n never sends a prompt: it names a task file that lives on this VM,
root-owned, and gets a run id back.

```
n8n (nucc, 192.168.1.143) --SSH, n8n-agents key--> sshd on agents
   --forced command--> /usr/local/bin/agent-run (as chris)
   --docker exec--> hermes container: hermes -z <prompt from the task file> -t <toolsets>
```

## SSH and the forced command

n8n connects as `chris` with its own key. In `~/.ssh/authorized_keys` that key is restricted
to one program and one source address:

```
restrict,command="/usr/local/bin/agent-run",from="192.168.1.143" ssh-ed25519 <public-key> n8n-agents
```

- `restrict`: no shell, no port/agent/X11 forwarding, no PTY.
- `command=...`: whatever n8n asks to run, sshd runs `agent-run` instead and passes the
  requested text in `$SSH_ORIGINAL_COMMAND`. `agent-run` takes no arguments from argv.
- `from=...`: the key works only from nucc.

The line is added by hand (LOGINS.md, "agent-run"); `bootstrap.sh --with-hermes` only checks
it and warns if the `n8n-agents` key lacks these exact options. The private key lives only in
n8n's credential store.

`agent-run` accepts one lowercase verb and at most one argument of `[A-Za-z0-9-]`, 80 chars in
all. Anything else (`;`, `$( )`, paths, a `cd / ;` prefix, extra words) is
`{"error":"rejected command"}`. It refuses to run as root.

## Verbs

Every reply is one line on stdout. Errors are `{"error":"..."}` with exit 2 (bad input) or
exit 1 (unknown run id, run still running). `result` is the one verb that returns plain text.

| Verb | Reply |
|---|---|
| `ping` | `{"ok":true,"host":"agents"}` |
| `start <task>` | `{"run_id":"20261209-153012-a1b2c3","state":"started"}`, or `{"state":"busy"}` (exit 0) while another run is going |
| `status <run_id>` | see below; `state` is `running`, `done`, `failed` or `timeout` |
| `result <run_id>` | the run's final answer as plain text (first 512 KiB) |

`status` while running and when done:

```json
{"run_id":"20261209-153012-a1b2c3","task":"smoke","state":"running","started":"2026-12-09T15:30:12Z","finished":null,"summary":null,"tokens_in":null,"tokens_out":null,"model":null}
{"run_id":"20261209-153012-a1b2c3","task":"smoke","state":"done","started":"2026-12-09T15:30:12Z","finished":"2026-12-09T15:30:20Z","summary":"1","tokens_in":7795,"tokens_out":64,"model":"mistral-large-4-0"}
```

`summary` is the first line of the answer (done), `timed out after N min` (timeout) or
`exit N: <reason>` (failed), capped at 300 chars. A run still marked `running` when nobody holds
the lock (VM restart, runner killed) is turned into `failed`, summary `runner lost (...)`, on the
next `status`.

Errors you may see: `unknown verb`, `usage: start <task>`, `invalid task name`,
`unknown task`, `invalid run_id`, `unknown run_id` (exit 1), `run still running` (exit 1), and
the task-file errors below.

## Task files

`/usr/local/share/agent-run/tasks/<task>.md`, root-owned, installed by
`bootstrap.sh --with-hermes` from `agent-run/tasks/` in this repo. Task names: `[a-z0-9-]`,
1–40 chars. Example (`smoke.md`):

```markdown
---
description: Smoke test for agent-run (APB-36). Read-only.
toolsets: [file]
timeout_minutes: 5
---
List /work and reply with the number of entries, then the word done.
```

Front matter between two `---` lines, then the prompt (must not be empty). Keys:

| Key | Required | Meaning |
|---|---|---|
| `description` | no | free text for people; not sent to Hermes |
| `toolsets` | **yes** | Hermes toolsets, `[a, b]` or `a, b`; passed as `hermes -t`. See the denylist below |
| `timeout_minutes` | no | 1–240, default 30 |
| `model` | no | one of the allowlist `MODELS` in the script: `mistral-large-4-0`, `mistral-small-2603`. Without it Hermes uses its default, `mistral-large-4-0` |

Any other key, a file over 16 KiB, a missing or unclosed front matter block or an empty
prompt is refused (exit 2). Task files are checked on every `start`, before the lock is taken.

### Toolset denylist (option 1)

A task may **not** use a toolset that lets Hermes start processes. `DENIED_TOOLSETS` at the
top of the script lists them:

| Denied | Why |
|---|---|
| `terminal`, `code_execution`, `process` | the policy: shell commands, Python runs, background process tools |
| `terminal_tools`, `coding`, `debugging`, `all`, `hermes-*` | Hermes v0.23.6 names that expand to the same tools (`terminal`, `process_manage`, `execute_code`): a legacy alias, presets, everything, the platform bundles |

**Why:** a command started by Hermes's terminal tool runs in its own session and can keep
running after Hermes is stopped on a timeout. Rather than relying only on cleaning up after
the fact, tasks run through agent-run don't get those tools at all (decision 2026-12-09, Jon).
A task that lists one fails with `{"error":"toolset not allowed for agent-run: <name>"}`,
exit 2, before the lock is taken and before Hermes starts.

**Backstop:** the `WATCHDOG` (inside the container) still records every process Hermes starts
and kills any that is left after the run or on a timeout (TERM, 10 s, KILL). It never touches
processes that aren't descendants of that run's Hermes, so the gateway is left alone.

When Hermes is upgraded, re-check the list: `docker exec -u hermes hermes ...` and look in
`/opt/hermes/tools/toolsets.py` for any new toolset that includes `terminal`,
`process_manage` or `execute_code`.

## One run at a time

`start` takes an exclusive `flock` on `~/runs/.lock` and hands it to the detached runner,
which holds it until Hermes has exited and `state.json` is final. A second `start` gets
`{"state":"busy"}` (exit 0); n8n should wait and retry, not queue. The timeout is enforced by
the watchdog inside the container; a host-side `timeout` (task timeout + 2 min) is only there
in case `docker exec` itself hangs.

## Where runs live

`~/runs/<run_id>/` (mode 700), newest 50 kept; older folders are deleted on the next `start`.

| File | What |
|---|---|
| `state.json` | what `status` reports, plus `exit_code` |
| `prompt.md`, `task.env` | the prompt and settings this run used (copied at start) |
| `result.md` | Hermes's answer (stdout), capped at 512 KiB |
| `log` | Hermes's stderr and the watchdog's lines (`killed N leftover tool process(es)`) |
| `usage.json` | tokens and model, from `hermes --usage-file` |

## Add a new task

1. Write `agent-run/tasks/<name>.md` on a branch. Use only the toolsets it needs; none from
   the denylist. Keep the prompt self-contained: it is all Hermes gets.
2. Try it locally without SSH (runs real Hermes, writes to `~/runs`):
   ```bash
   AGENT_RUN_TASKS=$PWD/agent-run/tasks SSH_ORIGINAL_COMMAND="start <name>" agent-run/agent-run
   SSH_ORIGINAL_COMMAND="status <run_id>" agent-run/agent-run
   ```
   (`AGENT_RUN_TASKS` is ignored when `SSH_CONNECTION` is set, i.e. for SSH callers; run it
   from a local shell or prefix `env -u SSH_CONNECTION`.)
3. PR, merge, then on the VM `./bootstrap.sh --with-hermes` installs it (needs sudo).
4. Point the n8n workflow's `start` command at the new name.

## Tests

`scripts/test-agent-run.sh` (about 100 s; `--quick` skips the timeout test) runs the script
with a temporary `HOME`, test task files via `AGENT_RUN_TASKS`, and fake `docker` and
`hermes` commands, so it never starts real Hermes or touches `~/runs`. It covers input
checks, task-file checks, the denylist, busy, leftover-process cleanup and timeout.

## n8n side

Workflow **Agent run – start and collect** on nucc: `start` → wait → `status` loop →
`result` → Telegram, with busy and error paths. Gotchas found in testing:

- **SSH node, Working Directory:** set it to the expression `{{ "" }}`. With any value
  (the default is `/`) n8n sends `cd / ; <command>` and agent-run rejects it
  (`{"error":"rejected command"}`).
- **The SSH node shows success even when agent-run returns an error.** Branch on `code`
  (exit status: 0 ok, 1 unknown/still running, 2 bad input or task refused) and parse `stdout`
  as JSON. `result` returns plain text, not JSON.
- **Model:** Hermes's default model is `mistral-large-4-0`; a task without `model:` uses it,
  and `status` reports the model actually used.
