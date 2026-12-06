#!/usr/bin/env bats
# container/idle-watch.sh: idle and busy-without-window stops, Keep, job leases, unreadable counters.
# sleep and ps are fakes: each fake sleep is one check; a run script for sleep changes the CPU counter.

setup() {
  REAL_SLEEP="$(command -v sleep)"
  load '../helpers/common'
  setup_fakes sleep ps
  W="$REPO_ROOT/container/idle-watch.sh"
  T="$BATS_TEST_TMPDIR"
  export FNKC_IDLE_STAT="$T/cpu.stat" FNKC_IDLE_STATE="$T/idle" FNKC_IDLE_KEEP="$T/keep" FNKC_IDLE_JOBS="$T/jobs"
  echo 'usage_usec 1000' >"$FNKC_IDLE_STAT"
  fake_reply -- sleep
  # No window: only root processes (ps lists itself, so its output is never empty)
  fake_reply -o $'root ps\nroot sshd' -- ps
  # The process the watch stops (PID 1 in a container)
  "$REAL_SLEEP" 300 &
  TARGET=$!
  export FNKC_IDLE_STOP_PID="$TARGET"
}

teardown() {
  kill "$TARGET" 2>/dev/null || true
}

# busy_cpu: every check sees a full core used
busy_cpu() {
  printf '#!/usr/bin/env bash\nn=$(sed -n "s/^usage_usec //p" %q)\necho "usage_usec $((n + 60000000))" >%q\n' \
    "$FNKC_IDLE_STAT" "$FNKC_IDLE_STAT" >"$(fake_dir sleep)/run"
  chmod +x "$(fake_dir sleep)/run"
}

target_stopped() {
  local st=0
  wait "$TARGET" || st=$?
  [[ "$st" -eq 143 ]]
}

@test "idle-watch refuses a bad setting and does nothing for 0 minutes" {
  FNKC_IDLE_MINUTES='5; rm' run "$W"
  assert_status 1
  assert_output_contains "bad setting"
  FNKC_IDLE_MINUTES=3 FNKC_IDLE_STOP_PID=0 run "$W"
  assert_status 1
  FNKC_IDLE_MINUTES=0 run "$W"
  assert_status 0
  refute_called sleep
}

@test "idle-watch turns itself off without a CPU counter" {
  rm "$FNKC_IDLE_STAT"
  FNKC_IDLE_MINUTES=3 run "$W"
  assert_status 0
  grep -qx "off=no $FNKC_IDLE_STAT" "$FNKC_IDLE_STATE"
  refute_called sleep
}

@test "idle-watch stops the container after the idle minutes without windows or CPU" {
  FNKC_IDLE_MINUTES=3 run "$W"
  assert_status 0
  assert_output_contains "idle for 3 minutes"
  [[ "$(fake_calls sleep | wc -l)" -eq 3 ]]
  grep -qx 'idle=3' "$FNKC_IDLE_STATE"
  grep -qx 'stop_in=4317' "$FNKC_IDLE_STATE"
  target_stopped
}

@test "idle-watch never stops while a window is open" {
  fake_reply -o $'analyst bash\nanalyst sshd-session\nroot sshd-session\nroot ps' -- ps
  fake_reply -n 5 -s 1 -- sleep
  FNKC_IDLE_MINUTES=2 run "$W"
  assert_status 0
  grep -qx 'sessions=1' "$FNKC_IDLE_STATE"
  grep -qx 'idle=0' "$FNKC_IDLE_STATE"
  kill -0 "$TARGET"
}

@test "idle-watch counts a failed ps as a window, never as idle" {
  fake_reply -s 1 -e 'ps: boom' -- ps
  fake_reply -n 4 -s 1 -- sleep
  FNKC_IDLE_MINUTES=1 run "$W"
  assert_status 0
  assert_output_contains "cannot count SSH sessions"
  kill -0 "$TARGET"
}

@test "idle-watch counts empty ps output as a failure, never as idle" {
  fake_reply -o '' -- ps
  fake_reply -n 4 -s 1 -- sleep
  FNKC_IDLE_MINUTES=1 run "$W"
  assert_status 0
  assert_output_contains "cannot count SSH sessions"
  kill -0 "$TARGET"
}

@test "idle-watch counts only the analyst's sshd processes, listing all processes" {
  fake_reply -o $'root sshd-session\nanalyst sshd-session\nanalyst sshd\nanalyst bash\nroot ps' -- ps
  fake_reply -n 2 -s 1 -- sleep
  FNKC_IDLE_MINUTES=5 run "$W"
  assert_status 0
  grep -qx 'sessions=2' "$FNKC_IDLE_STATE"
  assert_called ps -e -o user=,comm=
}

@test "idle-watch stops a busy container the limit after the last window, with a notice before" {
  busy_cpu
  FNKC_IDLE_MINUTES=1 FNKC_BUSY_NOTICE_MINUTES=2 FNKC_BUSY_STOP_MINUTES=3 run "$W"
  assert_status 0
  assert_output_contains "no window for 3 minutes (still busy)"
  grep -qx 'busy=1' "$FNKC_IDLE_STATE"
  grep -qx 'notice=1' "$FNKC_IDLE_STATE"
  grep -qx 'cpu=100' "$FNKC_IDLE_STATE"
  target_stopped
}

@test "idle-watch: Keep gives the full limit again from then on" {
  busy_cpu
  : >"$FNKC_IDLE_KEEP"
  FNKC_IDLE_MINUTES=1 FNKC_BUSY_STOP_MINUTES=3 run "$W"
  assert_output_contains "no window for 4 minutes"
  [[ ! -e "$FNKC_IDLE_KEEP" ]]
}

@test "idle-watch counts an unreadable CPU counter as busy" {
  printf '#!/usr/bin/env bash\nrm -f %q\n' "$FNKC_IDLE_STAT" >"$(fake_dir sleep)/run"
  chmod +x "$(fake_dir sleep)/run"
  FNKC_IDLE_MINUTES=2 FNKC_BUSY_STOP_MINUTES=3 run "$W"
  assert_output_contains "still busy"
  grep -qx 'busy=1' "$FNKC_IDLE_STATE"
}

@test "idle-watch: a live job lease keeps it busy, a dead one is removed, a symlinked jobs dir is not followed" {
  mkdir "$FNKC_IDLE_JOBS"
  : >"$FNKC_IDLE_JOBS/$TARGET"
  bash -c 'exit 0' &
  local dead=$!
  wait "$dead"
  : >"$FNKC_IDLE_JOBS/$dead"
  : >"$FNKC_IDLE_JOBS/not-a-pid"
  fake_reply -n 2 -s 1 -- sleep
  FNKC_IDLE_MINUTES=1 run "$W"
  assert_status 0
  grep -qx 'jobs=1' "$FNKC_IDLE_STATE"
  grep -qx 'busy=1' "$FNKC_IDLE_STATE"
  [[ ! -e "$FNKC_IDLE_JOBS/$dead" && -e "$FNKC_IDLE_JOBS/not-a-pid" ]]

  mkdir "$T/elsewhere"
  : >"$T/elsewhere/$dead"
  rm -r "$FNKC_IDLE_JOBS"
  ln -s "$T/elsewhere" "$FNKC_IDLE_JOBS"
  fake_reply -n 4 -s 1 -- sleep
  FNKC_IDLE_MINUTES=5 run "$W"
  grep -qx 'jobs=0' "$FNKC_IDLE_STATE"
  [[ -e "$T/elsewhere/$dead" ]]
}
