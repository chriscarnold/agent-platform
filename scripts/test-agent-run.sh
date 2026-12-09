#!/usr/bin/env bash
# test-agent-run.sh: local tests for agent-run/agent-run (APB-36). No SSH, no real Hermes.
#
# Runs the script from the repo with a throwaway HOME (so runs go to a temp ~/runs, never the
# real one), AGENT_RUN_TASKS pointing at test task files, and fake `docker` and `hermes`
# commands first on PATH. The fake docker runs agent-run's WATCHDOG with the host's /bin/sh,
# so the watchdog's timeout and leftover-process handling are tested too.
# Takes about 110 s (the timeout test waits for timeout_minutes: 1).
#
#   scripts/test-agent-run.sh            # all tests
#   scripts/test-agent-run.sh --quick    # skip the slow timeout test
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
AR="$REPO_DIR/agent-run/agent-run"
QUICK=0
[[ "${1:-}" == "--quick" ]] && QUICK=1

T=$(mktemp -d)
cleanup() {
  # stop any fake tool process a failed test left behind (only ours: they carry the marker)
  pkill -f "agent-run-test-marker-$$" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup EXIT
MARK="agent-run-test-marker-$$"
mkdir -p "$T/home" "$T/tasks" "$T/bin" "$T/data"

# --- fakes -------------------------------------------------------------------
# docker inspect -> the fake data dir; docker exec [-w DIR] CONTAINER cmd... -> run cmd here.
cat > "$T/bin/docker" <<EOF
#!/usr/bin/env bash
case "\$1" in
  inspect) echo "$T/data" ;;
  exec) shift
        while [[ "\$1" == -* ]]; do [[ "\$1" == -w ]] && shift; shift; done
        shift                      # container name
        exec "\$@" ;;
  *) exit 1 ;;
esac
EOF
# hermes: FAKE_MODE ok|sleep|leftover|hang. Writes usage to the --usage-file path (mapped
# from /opt/data to the fake data dir). Fake tool processes carry \$MARK in their argv.
cat > "$T/bin/hermes" <<EOF
#!/usr/bin/env bash
usage=""
while (( \$# )); do [[ "\$1" == --usage-file ]] && usage=\${2/\/opt\/data/$T/data}; shift; done
[[ -n "\$usage" ]] && echo '{"input_tokens":11,"output_tokens":2,"model":"fake-model"}' > "\$usage"
case "\${FAKE_MODE:-ok}" in
  ok)       echo "fake answer" ;;
  sleep)    sleep 6; echo "slept" ;;
  leftover) setsid bash -c "exec -a $MARK-leftover sleep 300" < /dev/null > /dev/null 2>&1 &
            sleep 3; echo "left one behind" ;;
  hang)     setsid bash -c "exec -a $MARK-hang sleep 600" < /dev/null > /dev/null 2>&1 &
            sleep 600 ;;
esac
EOF
chmod +x "$T/bin/docker" "$T/bin/hermes"

# --- helpers -----------------------------------------------------------------
# ar "<ssh command>" : run agent-run as sshd would; sets OUT and RC
ar() {
  RC=0
  OUT=$(env -u SSH_CONNECTION HOME="$T/home" PATH="$T/bin:$PATH" AGENT_RUN_TASKS="$T/tasks" \
        SSH_ORIGINAL_COMMAND="$1" "$AR" 2>&1) || RC=$?
}
task() {  # task NAME FRONT-MATTER-LINES... (prompt is added)
  local name=$1; shift
  { echo "---"; printf '%s\n' "$@"; echo "---"; echo "Say hello."; } > "$T/tasks/$name.md"
}
PASS=0 FAIL=0 ROWS=()
check() {  # check "name" "expected" condition...
  local name=$1 exp=$2; shift 2
  if "$@"; then PASS=$((PASS + 1)); ROWS+=("| $name | $exp | pass |")
  else FAIL=$((FAIL + 1)); ROWS+=("| $name | $exp | **FAIL** (rc=$RC, out=${OUT:0:120}) |"); fi
}
is() { [[ "$OUT" == "$1" && "$RC" == "$2" ]]; }
has() { [[ "$OUT" == *"$1"* && "$RC" == "$2" ]]; }
lock_free() { [[ ! -e "$T/home/runs/.lock" ]] || flock -n "$T/home/runs/.lock" true; }
no_runs() { ! compgen -G "$T/home/runs/2*" > /dev/null; }
refused_clean() { has "$1" 2 && lock_free && no_runs; }
run_id() { python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["run_id"])' "$OUT" 2>/dev/null || echo none; }
wait_state() {  # wait_state ID SECONDS: poll status until not running
  local i
  for (( i = 0; i < $2; i++ )); do
    ar "status $1"; [[ "$OUT" != *'"state":"running"'* ]] && return 0; sleep 1
  done
  return 1
}
alive() { pgrep -f "$MARK-$1" > /dev/null; }
gone() { ! alive "$1"; }
one_json_line() {
  [[ "$OUT" != *$'\n'* ]] && python3 -I -c 'import json,sys; json.loads(sys.argv[1])' "$OUT" 2>/dev/null
}
# shellcheck source=/dev/null
toolsets_passed() { ( . "$T/home/runs/$1/task.env" && [[ "$RUN_TOOLSETS" == "$2" ]] ); }

# --- input checks ------------------------------------------------------------
ar "ping";                 check "ping" '{"ok":true,"host":"agents"}' is '{"ok":true,"host":"agents"}' 0
ar "ls";                   check "unknown verb" 'error, exit 2' is '{"error":"unknown verb"}' 2
ar "";                     check "empty command" 'error, exit 2' has "rejected command" 2
ar "status";               check "status without id" 'usage, exit 2' has "usage: status <run_id>" 2
ar "start";                check "start without task" 'usage, exit 2' has "usage: start <task>" 2
ar "cd / ; ping";          check "n8n cd prefix" 'rejected, exit 2' has "rejected command" 2
ar 'start smoke; id';      check "injection ;" 'rejected, exit 2' has "rejected command" 2
# shellcheck disable=SC2016  # literal $(id) on purpose
ar 'start $(id)';          check "injection \$()" 'rejected, exit 2' has "rejected command" 2
ar 'start ../etc/passwd';  check "path traversal" 'rejected, exit 2' has "rejected command" 2
ar "start a b";            check "two arguments" 'rejected, exit 2' has "rejected command" 2
ar "start $(printf 'a%.0s' {1..80})"; check "command > 80 chars" 'error, exit 2' has "command too long" 2
ar "start Smoke";          check "task name uppercase" 'error, exit 2' has "invalid task name" 2
ar "start nosuchtask";     check "unknown task" 'error, exit 2' has "unknown task" 2
ar "status 123";           check "bad run_id" 'error, exit 2' has "invalid run_id" 2
ar "status 20260101-000000-abcdef"; check "unknown run_id" 'error, exit 1' has "unknown run_id" 1
ar "result 20260101-000000-abcdef"; check "result unknown run_id" 'error, exit 1' has "unknown run_id" 1
RC=0; OUT=$(env -u SSH_CONNECTION HOME="$T/home" "$AR" ping 2>&1) || RC=$?
check "argv arguments" 'error, exit 2' has "no arguments accepted" 2

# --- task-file validation ----------------------------------------------------
printf 'toolsets: [file]\n---\nhi\n' > "$T/tasks/nofm.md"
ar "start nofm";  check "no front matter" 'refused, no lock/run' refused_clean "task has no front matter"
printf -- '---\ntoolsets: [file]\n' > "$T/tasks/open.md"
ar "start open";  check "front matter not closed" 'refused' refused_clean "front matter not closed"
task badkey "toolsets: [file]" "prompt_extra: x"
ar "start badkey"; check "unknown key" 'refused' refused_clean "unknown front matter key"
task nots "description: x"
ar "start nots";  check "no toolsets" 'refused' refused_clean "task has no toolsets"
task badts "toolsets: [file, 'web']"
ar "start badts"; check "bad toolset name" 'refused' refused_clean "bad toolset name"
task tmo0 "toolsets: [file]" "timeout_minutes: 0"
ar "start tmo0";  check "timeout 0" 'refused' refused_clean "timeout_minutes must be"
task tmo999 "toolsets: [file]" "timeout_minutes: 999"
ar "start tmo999"; check "timeout 999" 'refused' refused_clean "timeout_minutes must be"
task badmodel "toolsets: [file]" "model: gpt-5"
ar "start badmodel"; check "model not in allowlist" 'refused' refused_clean "model not allowed"
printf -- '---\ntoolsets: [file]\n---\n   \n' > "$T/tasks/noprompt.md"
ar "start noprompt"; check "empty prompt" 'refused' refused_clean "task has no prompt"
head -c 20000 /dev/zero | tr '\0' a > "$T/tasks/big.md"
ar "start big";   check "task file > 16 KiB" 'refused' refused_clean "task file too large"

# --- toolset allowlist: everything not listed is refused ---------------------
# Jon's decisions (cronjob ... mcp-*), the process-starting toolsets, presets/bundles that
# include them (coding, all, hermes-cli), a plugin toolset and a name Hermes doesn't have.
n=0
for ts in cronjob delegation browser computer_use clarify mcp-filesystem \
          terminal code_execution process coding all hermes-cli \
          hermes-mobile-app-connector nosuchtoolset; do
  n=$((n + 1)); task "deny-$n" "toolsets: [$ts]"     # task names may not contain _
  ar "start deny-$n"
  check "refused: $ts" "refused, exit 2, no lock/run" refused_clean "toolset not allowed for agent-run: $ts"
done
task mix "toolsets: [file, web, terminal]"
ar "start mix"; check "mix file,web,terminal" 'refused (names terminal)' refused_clean "toolset not allowed for agent-run: terminal"
task mix2 "toolsets: [cronjob, file]"
ar "start mix2"; check "mix cronjob,file" 'refused (names cronjob)' refused_clean "not allowed for agent-run: cronjob"
check "refusal is one line of JSON" 'single-line JSON' one_json_line

# each allowed toolset on its own is accepted and runs (fake Hermes)
for ts in file web search todo memory; do
  task "allow-$ts" "toolsets: [$ts]"
  ar "start allow-$ts"; check "allowed: $ts" 'started' has '"state":"started"' 0
  id=$(run_id); wait_state "$id" 20 || true
  check "  ...done" 'state done' has '"state":"done"' 0
  check "  ...toolsets passed on" "-t $ts" toolsets_passed "$id" "$ts"
done

# --- allowed toolsets: real run with the fake Hermes -------------------------
task ok "description: allowed toolsets" "toolsets: [file, web, todo, memory]" "model: mistral-small-2603"
ar "start ok"; check "allowed file,web,todo,memory together" 'started' has '"state":"started"' 0
id=$(run_id); wait_state "$id" 20 || true
check "  ...status done" 'done, tokens, model' has '"state":"done"' 0
check "  ...usage parsed" 'tokens_in 11' has '"tokens_in":11,"tokens_out":2,"model":"fake-model"' 0
ar "result $id"; check "  ...result" 'plain text' is "fake answer" 0
check "  ...lock released" 'lock free' lock_free
check "  ...toolsets passed on" 'file,web,todo,memory' toolsets_passed "$id" file,web,todo,memory

# --- busy --------------------------------------------------------------------
export FAKE_MODE=sleep
ar "start ok"; id=$(run_id)
ar "start ok"; check "second start while running" '{"state":"busy"}' is '{"state":"busy"}' 0
ar "result $id"; check "result while running" 'error, exit 1' has "run still running" 1
wait_state "$id" 20 || true
check "  ...first run done after" 'done' has '"state":"done"' 0
check "  ...lock released" 'lock free' lock_free

# --- watchdog: leftover tool process after a normal exit ---------------------
export FAKE_MODE=leftover
ar "start ok"; id=$(run_id); wait_state "$id" 20 || true
check "leftover tool process" 'run done' has '"state":"done"' 0
sleep 1
check "  ...leftover killed" 'no process left' gone leftover
check "  ...logged" 'killed 1 leftover' grep -q "killed 1 leftover" "$T/home/runs/$id/log"

# --- timeout -----------------------------------------------------------------
if (( QUICK )); then
  ROWS+=("| timeout (timeout_minutes: 1) | state timeout, lock free | skipped (--quick) |")
else
  export FAKE_MODE=hang
  task slow "toolsets: [file]" "timeout_minutes: 1"
  ar "start slow"; id=$(run_id)
  sleep 5
  check "timeout: tool process running" 'alive before timeout' alive hang
  wait_state "$id" 100 || true
  check "timeout after 1 min" 'state timeout' has '"state":"timeout"' 0
  check "  ...summary" 'timed out after 1 min' has '"summary":"timed out after 1 min"' 0
  check "  ...lock released" 'lock free' lock_free
  FAKE_MODE=ok; ar "start ok"; check "  ...next start accepted" 'started' has '"state":"started"' 0
  wait_state "$(run_id)" 20 || true
  check "  ...tool process killed" 'none left' gone hang
fi
unset FAKE_MODE

# --- report ------------------------------------------------------------------
echo "| Test | Expected | Result |"
echo "|---|---|---|"
printf '%s\n' "${ROWS[@]}"
echo
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
