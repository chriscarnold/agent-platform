#!/usr/bin/env bash
# agents-health: heartbeat for the agents VM, reported to healthchecks.io.
#
# Run by agents-health.timer every 5 minutes (as root). Checks the VM and then:
#   all OK      -> POST to $HC_URL       (body: short summary)
#   any problem -> POST to $HC_URL/fail  (body: short list of reasons)
# The body never contains secrets; the ping URL itself is never printed.
#
# HC_URL is read from /etc/agents-health.env (root:root, 0600), from the line
# that starts with "HC_URL=". The file is parsed, not sourced.
#
# Thresholds (override with environment variables, e.g. `systemctl edit agents-health.service`):
#   DISK_MAX=85        fail if disk use %  > DISK_MAX  on any of HEALTH_PATHS
#   INODE_MAX=85       fail if inode use % > INODE_MAX on any of HEALTH_PATHS
#   MEM_AVAIL_MIN=10   fail if MemAvailable % of MemTotal < MEM_AVAIL_MIN
#   SWAP_MAX=50        fail if swap use % > SWAP_MAX (skipped when there is no swap)
#   LOAD_FACTOR=2      fail if 5-min load average > LOAD_FACTOR x CPU cores
#   HEALTH_PATHS="/ /var/lib/docker"
#   CHECK_DOCKER=1     set 0 to skip the docker service and container checks
#
# Other variables:
#   DRY_RUN=1          print the result, do not ping
#   AGENTS_HEALTH_ENV  path of the env file (default /etc/agents-health.env)
#
# Exit codes: 0 = reported (or dry run), 1 = could not report (no URL, ping failed).
set -euo pipefail

ENV_FILE=${AGENTS_HEALTH_ENV:-/etc/agents-health.env}
DISK_MAX=${DISK_MAX:-85}
INODE_MAX=${INODE_MAX:-85}
MEM_AVAIL_MIN=${MEM_AVAIL_MIN:-10}
SWAP_MAX=${SWAP_MAX:-50}
LOAD_FACTOR=${LOAD_FACTOR:-2}
HEALTH_PATHS=${HEALTH_PATHS:-"/ /var/lib/docker"}
CHECK_DOCKER=${CHECK_DOCKER:-1}
DRY_RUN=${DRY_RUN:-0}

problems=()
summary=()

problem() { problems+=("$1"); }

# --- disk and inodes ---------------------------------------------------------
seen_mounts=" "
for path in $HEALTH_PATHS; do
  if [[ ! -e "$path" ]]; then
    summary+=("$path: absent")
    continue
  fi
  read -r mount pcent ipcent < <(df --output=target,pcent,ipcent "$path" | awk 'NR==2 {print $1, $2, $3}')
  [[ "$seen_mounts" == *" $mount "* ]] && continue
  seen_mounts+="$mount "
  pcent=${pcent%\%}
  ipcent=${ipcent%\%}
  summary+=("$mount disk ${pcent}% inodes ${ipcent}%")
  if [[ "$pcent" =~ ^[0-9]+$ ]] && (( pcent > DISK_MAX )); then
    problem "disk $mount ${pcent}% > ${DISK_MAX}%"
  fi
  # some filesystems (e.g. btrfs) report "-" for inodes
  if [[ "$ipcent" =~ ^[0-9]+$ ]] && (( ipcent > INODE_MAX )); then
    problem "inodes $mount ${ipcent}% > ${INODE_MAX}%"
  fi
done

# --- memory and swap ---------------------------------------------------------
read -r mem_total mem_avail swap_total swap_free < <(awk '
  /^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} /^SwapTotal:/ {st=$2} /^SwapFree:/ {sf=$2}
  END {print t, a, st, sf}' /proc/meminfo)
mem_avail_pct=$(( mem_avail * 100 / mem_total ))
summary+=("mem avail ${mem_avail_pct}%")
if (( mem_avail_pct < MEM_AVAIL_MIN )); then
  problem "RAM available ${mem_avail_pct}% < ${MEM_AVAIL_MIN}%"
fi
if (( swap_total > 0 )); then
  swap_pct=$(( (swap_total - swap_free) * 100 / swap_total ))
  summary+=("swap ${swap_pct}%")
  if (( swap_pct > SWAP_MAX )); then
    problem "swap ${swap_pct}% > ${SWAP_MAX}%"
  fi
else
  summary+=("swap none")
fi

# --- load --------------------------------------------------------------------
cores=$(nproc)
load5=$(awk '{print $2}' /proc/loadavg)
summary+=("load5 ${load5}/${cores} cores")
if awk -v l="$load5" -v c="$cores" -v f="$LOAD_FACTOR" 'BEGIN {exit !(l > c * f)}'; then
  problem "load5 ${load5} > ${LOAD_FACTOR}x${cores} cores"
fi

# --- docker ------------------------------------------------------------------
if [[ "$CHECK_DOCKER" == 1 ]]; then
  if systemctl is-active --quiet docker; then
    summary+=("docker active")
    if ! unhealthy=$(docker ps --filter health=unhealthy --format '{{.Names}}' 2>/dev/null) ||
       ! restarting=$(docker ps --filter status=restarting --format '{{.Names}}' 2>/dev/null); then
      problem "docker ps failed"
    else
      [[ -n "$unhealthy" ]] && problem "unhealthy: $(echo "$unhealthy" | paste -sd, -)"
      [[ -n "$restarting" ]] && problem "restarting: $(echo "$restarting" | paste -sd, -)"
    fi
  else
    problem "docker service not active"
  fi
fi

# --- report ------------------------------------------------------------------
host=$(hostname)
if (( ${#problems[@]} )); then
  status=fail
  body="$host FAIL: $(IFS=';'; echo "${problems[*]}")"
else
  status=ok
  body="$host OK: $(IFS=','; echo "${summary[*]}")"
fi

if [[ "$DRY_RUN" == 1 ]]; then
  echo "[dry-run] would ping: $status"
  echo "[dry-run] body: $body"
  exit 0
fi

hc_url=""
if [[ -r "$ENV_FILE" ]]; then
  hc_url=$(grep -m1 '^HC_URL=' "$ENV_FILE" | cut -d= -f2- | tr -d '"'"'"'[:space:]' || true)
fi
if [[ -z "$hc_url" ]]; then
  echo "agents-health: no HC_URL= line in $ENV_FILE (or not readable); status was $status: $body" >&2
  exit 1
fi
if [[ "$hc_url" != https://* ]]; then
  echo "agents-health: HC_URL in $ENV_FILE does not start with https://" >&2
  exit 1
fi

url=$hc_url
[[ "$status" == fail ]] && url="$hc_url/fail"

if curl -fsS -o /dev/null -m 10 --retry 3 --data-raw "$body" "$url"; then
  echo "agents-health: pinged $status: $body"
else
  echo "agents-health: ping failed (status was $status: $body)" >&2
  exit 1
fi
