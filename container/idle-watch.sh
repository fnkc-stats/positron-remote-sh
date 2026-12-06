#!/usr/bin/env bash
# fnkc-idle-watch: stops the container when nobody uses it. R10 copies it into the container as
# /usr/local/bin/fnkc-idle-watch; the entrypoint starts it as root. FNKC_IDLE_MINUTES 0 (the default) means never.
# Stopping is a TERM to PID 1 (docker-init), which passes it on to the entrypoint (sshd ends; dependencies stay
# unchanged). The project files and Positron's settings are on volumes, so only what R and Python sessions hold in
# memory is lost; the next Open starts it again.
#
# Two rules, checked once per interval (one check counts as one minute):
#   idle:   no window (no SSH session) and quiet (under 5% of a core, no fnkc-projects run job) for FNKC_IDLE_MINUTES
#   no window, but busy: a long computation keeps running, for FNKC_BUSY_STOP_MINUTES (3 days) after the last window
#           closed. From FNKC_BUSY_NOTICE_MINUTES (24 h) on, the user's Positron offers Keep (fnkc-ctl agent keep):
#           it creates /run/fnkc-keep, which gives FNKC_BUSY_STOP_MINUTES more from then on.
# A window that connects again resets both.
#
# The state, as key=value lines, is in /run/fnkc-idle (agent list reads it).
# Settings only tests change: FNKC_IDLE_INTERVAL (seconds per check), FNKC_IDLE_STAT, FNKC_IDLE_STATE,
# FNKC_IDLE_KEEP, FNKC_IDLE_JOBS (paths) and FNKC_IDLE_STOP_PID (the process that gets TERM).
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

MINUTES="${FNKC_IDLE_MINUTES:-0}"
NOTICE="${FNKC_BUSY_NOTICE_MINUTES:-1440}"
LIMIT="${FNKC_BUSY_STOP_MINUTES:-4320}"
INTERVAL="${FNKC_IDLE_INTERVAL:-60}"
STOP_PID="${FNKC_IDLE_STOP_PID:-1}"
for v in "$MINUTES" "$NOTICE" "$LIMIT" "$INTERVAL" "$STOP_PID"; do
  [[ "$v" =~ ^[0-9]{1,9}$ ]] || {
    echo "fnkc-idle-watch: bad setting '${v//[[:cntrl:]]/?}'" >&2
    exit 1
  }
done
# 10# : a leading zero is decimal, not octal
MINUTES=$((10#$MINUTES)) NOTICE=$((10#$NOTICE)) LIMIT=$((10#$LIMIT)) INTERVAL=$((10#$INTERVAL))
STOP_PID=$((10#$STOP_PID))
((MINUTES > 0)) || exit 0
((INTERVAL > 0 && STOP_PID > 0)) || {
  echo "fnkc-idle-watch: bad setting: interval and stop pid must be above 0" >&2
  exit 1
}

STAT="${FNKC_IDLE_STAT:-/sys/fs/cgroup/cpu.stat}"
STATE="${FNKC_IDLE_STATE:-/run/fnkc-idle}"
KEEP="${FNKC_IDLE_KEEP:-/run/fnkc-keep}"
JOBS="${FNKC_IDLE_JOBS:-/tmp/fnkc-jobs}"
# Less than 5% of one CPU core on average over a check counts as quiet
QUIET_USEC=$((INTERVAL * 1000000 / 20))

# cpu_usec: the container's CPU time in microseconds, or nothing if the counter cannot be read
cpu_usec() {
  local line
  [[ -r "$STAT" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ^usage_usec\ ([0-9]{1,19})$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done <"$STAT" || true
}

# sessions: SSH sessions of the user, one "sshd" (or "sshd-session" in newer OpenSSH) process per connection.
# All processes are listed, not "ps -u analyst": procps exits 1 when the selection is empty, so with no
# window open that would read as a failure. The list always holds ps itself, so empty output is a failure too.
# If ps fails, the count is unknown: it prints nothing.
sessions() {
  local out line n=0
  out="$(ps -e -o user=,comm=)" || return 0
  [[ -n "$out" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*analyst[[:space:]]+sshd(-session)?[[:space:]]*$ ]]; then n=$((n + 1)); fi
  done <<<"$out"
  printf '%s\n' "$n"
}

# count_jobs: running fnkc-projects run jobs (lease files named by their PID); leases of ended jobs are removed.
# A symlinked jobs directory is not followed (root removes files in it).
count_jobs() {
  local lease pid n=0
  if [[ -d "$JOBS" && ! -L "$JOBS" ]]; then
    for lease in "$JOBS"/*; do
      [[ -f "$lease" && ! -L "$lease" ]] || continue
      pid="${lease##*/}"
      [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
      if kill -0 "$pid" 2>/dev/null; then n=$((n + 1)); else rm -f -- "$lease"; fi
    done
  fi
  printf '%s\n' "$n"
}

stop_container() {
  echo "fnkc-idle-watch: $1, stopping the container" >&2
  kill -TERM -- "$STOP_PID"
  exit 0
}

last="$(cpu_usec)"
if [[ -z "$last" ]]; then
  # Without the container's CPU counter a running computation cannot be told from idleness: never stop
  echo "fnkc-idle-watch: $STAT not available, automatic stop is off" >&2
  printf 'off=no %s\n' "$STAT" >"$STATE"
  exit 0
fi

idle=0
nowindow=0
limit="$LIMIT"
while sleep "$INTERVAL"; do
  now="$(cpu_usec)"
  if [[ -z "$now" ]]; then
    # The counter could not be read this time: unknown is not quiet, and the next check measures from the last value
    unread=1 used=0
  else
    unread=0 used=$((now - last)) last="$now"
    ((used >= 0)) || used=0
  fi
  s="$(sessions)"
  if [[ -z "$s" ]]; then
    # Sessions unknown: count it as a window, so nothing is stopped on a failed check
    echo "fnkc-idle-watch: cannot count SSH sessions (ps failed)" >&2
    s=1
  fi
  jobs="$(count_jobs)"
  busy=0
  if ((jobs > 0 || unread == 1 || used >= QUIET_USEC)); then busy=1; fi

  if ((s > 0)); then
    nowindow=0 limit="$LIMIT"
    rm -f -- "$KEEP"
  else
    nowindow=$((nowindow + 1))
    # Keep: the full time again, from now
    if [[ -f "$KEEP" ]]; then
      limit=$((nowindow + LIMIT))
      rm -f -- "$KEEP"
    fi
  fi
  if ((s == 0 && busy == 0)); then idle=$((idle + 1)); else idle=0; fi

  {
    printf '%s\n' "idle=$idle" "idle_limit=$MINUTES" "sessions=$s" "jobs=$jobs" \
      "cpu=$((used / (INTERVAL * 10000)))" "busy=$busy" "no_window=$nowindow"
    if ((s == 0)); then
      echo "stop_in=$((limit - nowindow))"
      if ((busy == 1 && nowindow >= NOTICE)); then echo 'notice=1'; fi
    fi
  } >"$STATE.tmp"
  mv -f -- "$STATE.tmp" "$STATE"

  ((idle < MINUTES)) || stop_container "idle for $MINUTES minutes"
  ((s > 0 || nowindow < limit)) || stop_container "no window for $nowindow minutes (still busy)"
done
