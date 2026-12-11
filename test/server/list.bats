#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats run --separate-stderr
# server/requests/list.sh through the gateway, with the fake docker: the ContainerInfo shape, ownership (other users',
# spoofed, restored and recovery containers never listed), memory from docker stats, the idle fields (idleState),
# hostile container output, and docker failures that must surface.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  NAME=fnkcsh-alice-proj
}

# set_config <jq args...>: edit agent.json.
set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# cid <name>: the 64-hex ID the fake docker gives the container of that name.
cid() {
  local sum
  sum="$(printf '%s' "$1" | sha256sum)"
  printf '%s\n' "${sum:0:64}"
}

# ctr <name> <user> <project> <running> [jq filter]: one container as docker container inspect shows it.
ctr() {
  jq -cn --arg name "/$1" --arg id "$(cid "$1")" --arg user "$2" --arg project "$3" --argjson running "$4" '
    {Id: $id, Name: $name,
      State: {Running: $running, Status: (if $running then "running" else "exited" end)},
      Config: {Image: "sha256:1111", Env: ["PATH=/usr/bin"],
        Labels: {"fnkcsh.managed": "1", "fnkcsh.user": $user, "fnkcsh.project": $project}},
      NetworkSettings: {Ports: {}}}' | jq -c "${5:-.}"
}

# containers <json>...: docker ps lists them, docker container inspect shows them.
containers() {
  local all
  all="$(jq -cs . <<<"$(printf '%s\n' "$@")")"
  fake_reply -o "$(jq -r '.[].Id' <<<"$all")" -- docker ps
  fake_reply -o "$all" -- docker container inspect
}

# idle_file <container> <text>: what docker exec ... head /run/fnkc-idle prints (exec is by the container's ID).
idle_file() {
  fake_reply -o "$2" -- docker exec -- "$(cid "$1")"
}

# iso_s <ISO time>: seconds since the epoch.
iso_s() {
  date -u -d "$1" +%s
}

@test "list: no containers is an empty list, nothing else is asked" {
  fake_reply -o '' -- docker ps
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$output" == '{"ok":true,"result":[]}' ]]
  assert_called docker ps -aq --no-trunc --filter label=fnkcsh.managed=1 --filter label=fnkcsh.user=alice
  [[ "$(fake_calls docker | wc -l)" -eq 1 ]]
}

@test "list: the user's project containers with the ContainerInfo fields" {
  local pin
  pin="ghcr.io/fnkc-stats/r-env@sha256:$(printf 'a%.0s' {1..64})"
  containers \
    "$(ctr "$NAME" alice proj true ".Config.Labels[\"fnkcsh.repository\"] = \"git@host.example:org/proj\"
      | .Config.Env += [\"FNKC_IMAGE_DIGEST=$pin\"]")" \
    "$(ctr fnkcsh-alice-old alice old false '.NetworkSettings.Ports["22/tcp"] = [{HostIp: "127.0.0.1", HostPort: "2222"}]')"
  fake_reply -o "$(printf '%s\t%s' "$NAME" '1.4GiB / 8GiB')" -- docker stats
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '.result[0]')" == '{"memory":"1.4GiB / 8GiB","project":"proj","repository":"git@host.example:org/proj","container":"fnkcsh-alice-proj","running":true,"state":"running","image":"'"$pin"'","sshPort":22}' ]]
  [[ "$(reply_field '.result[1]')" == '{"project":"old","container":"fnkcsh-alice-old","running":false,"state":"exited","image":"sha256:1111"}' ]]
  assert_called docker stats --no-stream --format $'{{.Name}}\t{{.MemUsage}}' -- "$NAME"
  refute grep -q '^docker exec' "$FAKE_DIR/calls.log"
}

@test "list: other users', spoofed, restored and recovery containers are never listed or asked about" {
  containers \
    "$(ctr "$NAME" alice proj true)" \
    "$(ctr fnkcsh-bob-proj bob proj true)" \
    "$(ctr fnkcsh-bob-x alice x true)" \
    "$(ctr fnkcsh-alice-y alice y true '.Config.Labels |= del(."fnkcsh.managed")')" \
    "$(ctr fnkcsh-alice-z alice z true '.Config.Labels["fnkcsh.restore"] = "1"')" \
    "$(ctr fnkcsh-alice-w alice other true)" \
    "$(ctr fnkcsh.recovery.alice.proj alice proj true)" \
    "$(ctr 'fnkcsh-alice-a;id' alice 'a;id' true '.Id = "id-hostile"')"
  fake_reply -o "$(printf '%s\t1MiB / 4GiB\nfnkcsh-bob-proj\t9GiB / 9GiB' "$NAME")" -- docker stats
  set_config '.idleMinutes = 30'
  idle_file "$NAME" 'no_window=0'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '[.result[].container]')" == '["fnkcsh-alice-proj"]' ]]
  [[ "$(reply_field '.result[0].memory')" == '"1MiB / 4GiB"' ]]
  assert_called docker stats --no-stream --format $'{{.Name}}\t{{.MemUsage}}' -- "$NAME"
  [[ "$(fake_calls docker | grep -c '^docker exec')" -eq 1 ]]
  assert_called docker exec -- "$(cid "$NAME")" head -c 4096 -- /run/fnkc-idle
}

@test "list: idle files are read by the inspected ID, never by name; an unexpected ID is an error" {
  set_config '.idleMinutes = 30'
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -o '' -- docker stats
  idle_file "$NAME" 'no_window=0'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  assert_called docker exec -- "$(cid "$NAME")" head -c 4096 -- /run/fnkc-idle
  refute grep -q -- "^docker exec -- $NAME " "$FAKE_DIR/calls.log"

  local bad
  for bad in '"id-short"' '"'"$(cid "$NAME" | tr a-f A-F)"'"' '"'"$(cid "$NAME")"'\tx"' '"'"$(cid "$NAME")"'\nx"' \
    '""' 'null' '7' '"-'"$(cid x | cut -c2-)"'"'; do
    : >"$FAKE_DIR/calls.log"
    rm -rf -- "$FAKE_DIR/docker/ps" "$FAKE_DIR/docker/container"
    # docker ps lists a valid ID; only what inspect says is hostile.
    fake_reply -o 'id-a' -- docker ps
    fake_reply -o "[$(ctr "$NAME" alice proj true ".Id = $bad")]" -- docker container inspect
    run --separate-stderr gateway 'agent list'
    assert_status 1
    [[ "$(reply_field .error)" == '"internal error: list failed (status 1)"' ]]
    refute grep -q '^docker exec' "$FAKE_DIR/calls.log"
  done
}

@test "list: containers gone between ps and inspect are skipped" {
  fake_reply -o $'id-a\nid-b' -- docker ps
  fake_reply -o "[$(ctr "$NAME" alice proj false)]" -e 'Error: No such container: id-b' -s 1 -- docker container inspect
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '[.result[].container]')" == '["fnkcsh-alice-proj"]' ]]
}

@test "list: a failing docker ps or inspect is an error, not an empty list" {
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker ps
  run --separate-stderr gateway 'agent list'
  assert_status 1
  [[ "$(reply_field '[.ok, has("result")]')" == '[false,false]' ]]
  [[ "$(reply_field .error)" == '"docker ps: docker failed with exit code 1 (details in the server journal)"' ]]
  [[ "$output$stderr" != *Cannot* ]]

  rm -rf -- "$FAKE_DIR/docker/ps"
  fake_reply -o 'id-a' -- docker ps
  fake_reply -e 'permission denied' -s 1 -- docker container inspect
  run --separate-stderr gateway 'agent list'
  assert_status 1
  [[ "$(reply_field '[.ok, has("result")]')" == '[false,false]' ]]

  rm -rf -- "$FAKE_DIR/docker/container"
  fake_reply -o 'not json' -- docker container inspect
  run --separate-stderr gateway 'agent list'
  assert_status 1
  [[ "$(reply_field .ok)" == false ]]
}

@test "list: failing or slow docker stats leaves memory out with a warning" {
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -e 'Error response from daemon: stats failed' -s 1 -- docker stats
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '[.result[] | has("memory")]')" == '[false]' ]]
  [[ "$stderr" == *'Warning: memory use not shown: docker failed with exit code 1 (details in the server journal)'* ]]

  rm -rf -- "$FAKE_DIR/docker/stats"
  fake_reply -s 124 -- docker stats
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$stderr" == *'memory use not shown'* ]]
  [[ "$(reply_field '[.result[] | [.project, .running, .metricsMissing]]')" == '[["proj",true,true]]' ]]
}

@test "list: hostile docker stats lines never reach the reply" {
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -o "$(printf '%s\t%s\nfnkcsh-alice-other\t1GiB / 2GiB' "$NAME" $'1GiB\x1b[31m / 2GiB')" -- docker stats
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '.result[0] | has("memory")')" == false ]]
  rm -rf -- "$FAKE_DIR/docker/stats"
  fake_reply -o "$(printf '%s\t%s' "$NAME" "$(printf 'x%.0s' {1..65})")" -- docker stats
  run --separate-stderr gateway 'agent list'
  [[ "$(reply_field '.result[0] | has("memory")')" == false ]]
}

@test "list: without idleMinutes the idle file is never read" {
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -o '' -- docker stats
  run --separate-stderr gateway 'agent list'
  assert_status 0
  refute grep -q '^docker exec' "$FAKE_DIR/calls.log"
  [[ "$(reply_field '.result[0] | [has("busy"), has("stopsAt"), has("noWindowSince"), has("notice")]')" == '[false,false,false,false]' ]]
}

@test "list: busy without a window: times from the idle checks, notice" {
  set_config '.idleMinutes = 120'
  containers "$(ctr "$NAME" alice proj true)" "$(ctr fnkcsh-alice-off alice off false)"
  fake_reply -o '' -- docker stats
  idle_file "$NAME" $'idle=0\nidle_limit=120\nsessions=0\njobs=0\ncpu=97\nbusy=1\nno_window=1500\nstop_in=2820\nnotice=1'
  local before after since stops
  before="$(date -u +%s)"
  run --separate-stderr gateway 'agent list'
  after="$(date -u +%s)"
  assert_status 0
  [[ "$(reply_field '.result[0] | [.busy, .notice]')" == '[true,true]' ]]
  since="$(jq -r '.result[0].noWindowSince' <<<"$output")"
  stops="$(jq -r '.result[0].stopsAt' <<<"$output")"
  [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$ ]]
  (($(iso_s "$since") >= before - 1500 * 60 - 1 && $(iso_s "$since") <= after - 1500 * 60))
  # 3 days after the last window closed: 1500 + 2820 checks of 60 s
  (($(iso_s "$stops") - $(iso_s "$since") == 4320 * 60))
  # The stopped container is not asked
  [[ "$(fake_calls docker | grep -c '^docker exec')" -eq 1 ]]
  [[ "$(reply_field '.result[1] | has("busy")')" == false ]]
}

@test "list: running containers' idle files are read concurrently" {
  set_config '.idleMinutes = 120'
  containers "$(ctr "$NAME" alice proj true)" "$(ctr fnkcsh-alice-other alice other true)" \
    "$(ctr fnkcsh-alice-slow alice slow true)"
  fake_reply -o '' -- docker stats
  fake_reply -o 'no_window=0' -s 124 -- docker exec -- "$(cid fnkcsh-alice-slow)"

  local fixture
  fixture="$(fake_dir docker exec -- "$(cid "$NAME")")/run"
  cat >"$fixture" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

case "$3" in
  "$(cat -- "$FAKE_DIR/proj.id")") self=proj peer=other busy=1 ;;
  "$(cat -- "$FAKE_DIR/other.id")") self=other peer=proj busy=0 ;;
  *) exit 99 ;;
esac
: >"$FAKE_DIR/$self.started"
# Each successful read requires the other read to have started before it finishes.
for ((attempt = 0; attempt < 100; attempt++)); do
  if [[ -f "$FAKE_DIR/$peer.started" ]]; then
    printf 'no_window=0\nbusy=%s\n' "$busy"
    exit 0
  fi
  sleep 0.05
done
exit 1
SH
  chmod +x -- "$fixture"
  cp -- "$fixture" "$(fake_dir docker exec -- "$(cid fnkcsh-alice-other)")/run"
  cid "$NAME" >"$FAKE_DIR/proj.id"
  cid fnkcsh-alice-other >"$FAKE_DIR/other.id"

  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '[.result[] | [.project, .busy]]')" == '[["proj",true],["other",false],["slow",null]]' ]]
}

@test "list: quiet without a window: the idle rule comes first; idleCheckSeconds scales the times" {
  set_config '.idleMinutes = 120 | .idleCheckSeconds = 30'
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -o '' -- docker stats
  idle_file "$NAME" $'idle=100\nidle_limit=120\nsessions=0\njobs=0\ncpu=0\nbusy=0\nno_window=100\nstop_in=4220'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '.result[0] | [.busy, has("notice")]')" == '[false,false]' ]]
  (($(iso_s "$(jq -r '.result[0].stopsAt' <<<"$output")") - $(iso_s "$(jq -r '.result[0].noWindowSince' <<<"$output")") == (100 + 20) * 30))
}

@test "list: a window open, an old or missing idle file, a failed read" {
  set_config '.idleMinutes = 120'
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -o '' -- docker stats
  idle_file "$NAME" $'idle=0\nidle_limit=120\nsessions=1\njobs=0\ncpu=3\nbusy=0\nno_window=0'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '.result[0] | {busy, noWindowSince, stopsAt, notice} | with_entries(select(.value != null))')" == '{"busy":false}' ]]

  local text
  for text in 'idle 3/120 min; ssh sessions: 0; cpu: 0% of a core' 'off=no /sys/fs/cgroup/cpu.stat'; do
    rm -rf -- "$FAKE_DIR/docker/exec"
    idle_file "$NAME" "$text"
    run --separate-stderr gateway 'agent list'
    assert_status 0
    [[ "$(reply_field '.result[0] | has("busy")')" == false ]]
  done

  rm -rf -- "$FAKE_DIR/docker/exec"
  fake_reply -e 'head: cannot open /run/fnkc-idle' -s 1 -- docker exec -- "$NAME"
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '[.result[0].container, (.result[0] | has("busy")), (.result[0] | has("metricsMissing"))]')" == '["fnkcsh-alice-proj",false,false]' ]]
  [[ "$stderr" != *'idle times not shown'* ]]
}

@test "list: hostile idle file contents only ever give the documented fields" {
  set_config '.idleMinutes = 120'
  containers "$(ctr "$NAME" alice proj true)"
  fake_reply -o '' -- docker stats
  local text
  for text in $'no_window=12345678901\nstop_in=1\nbusy=1' $'no_window=5\r\nstop_in=1' $'no_window=1=2' \
    $'no_window=-5\nstop_in=1' $'no_window=1e3\nstop_in=1' $'no_window=\xd9\xa3\nstop_in=1' \
    $'__proto__=1\nconstructor=2'; do
    rm -rf -- "$FAKE_DIR/docker/exec"
    idle_file "$NAME" "$text"
    run --separate-stderr gateway 'agent list'
    assert_status 0
    [[ "$(reply_field '.result[0] | has("busy") or has("stopsAt") or has("noWindowSince")')" == false ]]
  done

  # Large but well-formed counts give times or leave a field out, never null or an error.
  rm -rf -- "$FAKE_DIR/docker/exec"
  idle_file "$NAME" $'no_window=999999999\nstop_in=999999999\nbusy=1\nnotice=2'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '.result[0] | [.busy, has("noWindowSince"), (.stopsAt | test("^[0-9]{4}-")), has("notice")]')" == '[true,false,true,false]' ]]
  [[ "$(reply_field '[.. | nulls] | length')" == 0 ]]
}

# fake_clock <seconds>: `date -u +%s` in the gateway prints $FAKE_DIR/clock (fixtures move it on); other date calls
# are the real date. timeout calls are logged to $FAKE_DIR/timeouts and run the real timeout.
fake_clock() {
  local bin="$BATS_TEST_TMPDIR/gw-bin" real_date real_timeout
  real_date="$(command -v date)" real_timeout="$(command -v timeout)"
  printf '%s\n' "$1" >"$FAKE_DIR/clock"
  printf '#!/bin/bash\nif [[ "$*" == "-u +%%s" ]]; then cat -- %q; exit; fi\nexec %q "$@"\n' \
    "$FAKE_DIR/clock" "$real_date" >"$bin/date"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>%q\nexec %q "$@"\n' "$FAKE_DIR/timeouts" "$real_timeout" >"$bin/timeout"
  chmod +x -- "$bin/date" "$bin/timeout"
}

# fake_run <script> -- <docker words...>: the scenario runs <script> (bash, FAKE_DIR set).
fake_run() {
  local script="$1" d
  shift 2
  d="$(fake_dir "$@")"
  # set_clock <seconds>: replaces the clock file in one step, so a concurrent date never reads it half written.
  printf '#!/usr/bin/env bash\nset -euo pipefail\n%s\n%s\n' \
    'set_clock() { echo "$1" >"$FAKE_DIR/clock.$$"; mv -f -- "$FAKE_DIR/clock.$$" "$FAKE_DIR/clock"; }' "$script" >"$d/run"
  chmod +x -- "$d/run"
}

@test "list: a slow docker stats spends the metrics budget: identities and running state, marked, no idle reads" {
  set_config '.idleMinutes = 120'
  containers "$(ctr "$NAME" alice proj true)" "$(ctr fnkcsh-alice-other alice other true)" \
    "$(ctr fnkcsh-alice-old alice old false)"
  fake_clock 1000
  fake_run 'set_clock 1015; exit 124' -- docker stats
  run --separate-stderr gateway 'agent list'
  assert_status 0
  local want
  want='[["proj","fnkcsh-alice-proj",true,"running",false,false,true],["other","fnkcsh-alice-other",true,"running",false,false,true],["old","fnkcsh-alice-old",false,"exited",false,false,null]]'
  [[ "$(reply_field '[.result[] | [.project, .container, .running, .state, has("memory"), has("busy"), .metricsMissing]]')" == "$want" ]]
  refute grep -q '^docker exec' "$FAKE_DIR/calls.log"
  grep -qxF -- "-k 5 -- 10 docker stats --no-stream --format {{.Name}}"$'\t'"{{.MemUsage}} -- $NAME fnkcsh-alice-other" \
    "$FAKE_DIR/timeouts"
  [[ "$stderr" == *'memory use not shown'* && "$stderr" == *'idle times not shown for every project: the host did not answer within 15 s'* ]]
}

@test "list: idle reads get only what is left of the budget; a read cut off by it is marked, the others are kept" {
  set_config '.idleMinutes = 120'
  containers "$(ctr "$NAME" alice proj true)" "$(ctr fnkcsh-alice-other alice other true)"
  fake_clock 1000
  fake_run 'set_clock 1012; printf "%s\t1GiB / 8GiB\nfnkcsh-alice-other\t2GiB / 8GiB\n" "$6"' -- docker stats
  idle_file "$NAME" $'no_window=0\nbusy=1'
  fake_reply -s 124 -- docker exec -- "$(cid fnkcsh-alice-other)"
  run --separate-stderr gateway 'agent list'
  assert_status 0
  local want='[["proj","1GiB / 8GiB",true,null],["other","2GiB / 8GiB",null,true]]'
  [[ "$(reply_field '[.result[] | [.project, .memory, .busy, .metricsMissing]]')" == "$want" ]]
  [[ "$(grep -c -- '^-k 5 -- 3 docker exec -- ' "$FAKE_DIR/timeouts")" == 2 ]]
  [[ "$stderr" == *'idle times not shown for every project'* && "$stderr" != *'memory use not shown'* ]]
}

@test "list: with more running containers than readers, reads after the deadline are skipped and marked" {
  set_config '.idleMinutes = 120'
  local i all=()
  for ((i = 0; i < 10; i++)); do all+=("$(ctr "fnkcsh-alice-p$i" alice "p$i" true)"); done
  containers "${all[@]}"
  fake_clock 1000
  fake_reply -o '' -- docker stats
  # The first eight reads start together; each then takes the rest of the budget.
  fake_run ': >"$FAKE_DIR/started.$3"
for ((n = 0; n < 200; n++)); do
  started=("$FAKE_DIR"/started.*)
  ((${#started[@]} < 8)) || break
  sleep 0.05
done
set_clock 1015
printf "no_window=0\nbusy=0\n"' -- docker exec
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field '[.result[] | select(.busy == false and (has("metricsMissing") | not)) | .project] | length')" == 8 ]]
  [[ "$(reply_field '[.result[] | select(.metricsMissing == true and (has("busy") | not)) | .project]')" == '["p8","p9"]' ]]
  [[ "$(fake_calls docker | grep -c '^docker exec')" == 8 ]]
  refute grep -q -e "$(cid fnkcsh-alice-p8) head" -e "$(cid fnkcsh-alice-p9) head" "$FAKE_DIR/calls.log"
  [[ "$stderr" == *'idle times not shown for every project'* ]]
}

@test "list: takes no arguments" {
  run --separate-stderr gateway 'agent list proj'
  assert_status 1
  [[ "$(reply_field .ok)" == false ]]
  refute_called docker
}
