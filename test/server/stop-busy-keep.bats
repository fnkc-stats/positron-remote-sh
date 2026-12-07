#!/usr/bin/env bats
# server/requests/{stop,busy,keep}.sh through the gateway, with the fake docker: outcomes, qualified stop,
# ownership (other users' and spoofed containers), parseBusy, and docker failures that must surface.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  LOCKS="$BATS_TEST_TMPDIR/locks"
  set_config --arg d "$LOCKS" '.lockDir = $d'
  NAME=fnkcsh-alice-proj
  ID="$(printf 'c%.0s' {1..64})"
}

# set_config <jq args...>: edit agent.json.
set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# container <running> [repository] [user] [project] [id]: docker container inspect output for $NAME.
container() {
  jq -cn --arg name "/$NAME" --argjson running "$1" --arg repo "${2-}" --arg user "${3:-alice}" \
    --arg project "${4:-proj}" --arg id "${5-$ID}" '
    [{Id: $id, Name: $name, State: {Running: $running},
      Config: {Labels: ({"fnkcsh.managed": "1", "fnkcsh.user": $user, "fnkcsh.project": $project}
        + (if $repo == "" then {} else {"fnkcsh.repository": $repo} end))}}]'
}

# inspect_as <json>: the answer to docker container inspect -- $NAME.
inspect_as() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$NAME"
  fake_reply -o "$1" -- docker container inspect -- "$NAME"
}

no_container() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$NAME"
  fake_reply -e "Error: No such container: $NAME" -s 1 -- docker container inspect -- "$NAME"
}

refute_docker_verb() {
  refute grep -qE "^docker ($1)( |\$)" "$FAKE_DIR/calls.log"
}

# --- stop -------------------------------------------------------------------------------------------------------

@test "stop: no container is absent, nothing is stopped" {
  no_container
  run --separate-stderr gateway 'agent stop proj'
  assert_status 0
  [[ "$(reply_field .result)" == '{"stopped":false,"outcome":"absent"}' ]]
  refute_docker_verb stop
  [[ -f "$LOCKS/project-alice-proj.kernel" ]]
}

@test "stop: a running container is stopped with docker stop --time 90" {
  inspect_as "$(container true)"
  fake_reply -o "$NAME" -- docker stop
  run --separate-stderr gateway 'agent stop proj'
  assert_status 0
  [[ "$(reply_field .result)" == '{"stopped":true,"outcome":"stopped"}' ]]
  assert_called docker stop --time 90 -- "$NAME"
}

@test "stop: a stopped container is already-stopped" {
  inspect_as "$(container false)"
  run --separate-stderr gateway 'agent stop proj'
  assert_status 0
  [[ "$(reply_field .result)" == '{"stopped":true,"outcome":"already-stopped"}' ]]
  refute_docker_verb stop
}

@test "stop: a failing docker stop is an error, not stopped" {
  inspect_as "$(container true)"
  fake_reply -e 'Error response from daemon: cannot stop container' -s 1 -- docker stop
  run --separate-stderr gateway 'agent stop proj'
  assert_status 1
  [[ "$(reply_field .ok)" == false ]]
  [[ "$(reply_field 'has("result")')" == false ]]
}

@test "stop: a failing docker inspect is an error, nothing is stopped" {
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker container inspect
  run --separate-stderr gateway 'agent stop proj'
  assert_status 1
  [[ "$(reply_field .ok)" == false ]]
  refute_docker_verb stop
}

@test "stop: another user's or a spoofed container under the name is refused, never stopped" {
  local c
  for c in "$(container true '' bob)" "$(container true '' alice other)" \
    "$(container true | jq -c '.[0].Config.Labels |= del(."fnkcsh.managed")')" \
    "$(container true | jq -c '.[0].Config.Labels["fnkcsh.restore"] = "1"')" \
    "$(container true | jq -c '.[0].Name = "/fnkcsh-alice-proj.b"')"; do
    : >"$FAKE_DIR/calls.log"
    inspect_as "$c"
    run --separate-stderr gateway 'agent stop proj'
    assert_status 1
    [[ "$(reply_field .ok)" == false ]]
    refute_docker_verb stop
  done
}

@test "stop: user alice only ever looks at her own container name" {
  no_container
  run --separate-stderr gateway 'agent stop proj'
  assert_status 0
  [[ "$(fake_calls docker)" == "docker container inspect -- $NAME" ]]
}

@test "stop: hostile project names are refused before any docker call" {
  local p
  for p in '-rf' '../x' 'a;id' 'a$(id)' '.hidden' "$(printf 'a%.0s' {1..64})" 'proj ssh://h/r extra'; do
    run --separate-stderr gateway "agent stop $p"
    assert_status 1
    [[ "$(reply_field .ok)" == false ]]
  done
  refute_called docker
}

@test "stop (qualified): the same repository in another form is stopped" {
  local repo
  for repo in 'ssh://git@HOST.example:2222/org/proj.git/' 'git@host.example:org/proj' 'https://host.example/org/proj.git'; do
    : >"$FAKE_DIR/calls.log"
    inspect_as "$(container true 'ssh://git@host.example:2222/org/proj')"
    fake_reply -o "$NAME" -- docker stop
    run --separate-stderr gateway "agent stop proj $repo"
    assert_status 0
    [[ "$(reply_field .result)" == '{"stopped":true,"outcome":"stopped"}' ]]
    assert_called docker stop --time 90 -- "$NAME"
  done
}

@test "stop (qualified): another repository's container is left as it is and named" {
  inspect_as "$(container true 'git@host.example:other-org/proj')"
  run --separate-stderr gateway 'agent stop proj git@host.example:org/proj'
  assert_status 0
  [[ "$(reply_field .result)" == '{"stopped":false,"outcome":"other-repository","otherRepository":"git@host.example:other-org/proj"}' ]]
  refute_docker_verb stop
}

@test "stop (qualified): another host or a container without a repository label is other-repository" {
  inspect_as "$(container true 'git@elsewhere.example:org/proj')"
  run --separate-stderr gateway 'agent stop proj git@host.example:org/proj'
  assert_status 0
  [[ "$(reply_field .result.outcome)" == '"other-repository"' ]]
  inspect_as "$(container true)"
  run --separate-stderr gateway 'agent stop proj git@host.example:org/proj'
  assert_status 0
  [[ "$(reply_field .result)" == '{"stopped":false,"outcome":"other-repository","otherRepository":""}' ]]
  refute_docker_verb stop
}

@test "stop (qualified): a label with a newline inside is another repository, reported as it is" {
  inspect_as "$(container true $'git@host.example:org/proj\nx')"
  run --separate-stderr gateway 'agent stop proj git@host.example:org/proj'
  assert_status 0
  [[ "$(reply_field .result.otherRepository)" == '"git@host.example:org/proj\nx"' ]]
  refute_docker_verb stop
}

@test "stop (qualified): absent and already-stopped outcomes stay the same" {
  no_container
  run --separate-stderr gateway 'agent stop proj git@host.example:org/proj'
  [[ "$(reply_field .result)" == '{"stopped":false,"outcome":"absent"}' ]]
  inspect_as "$(container false 'git@host.example:org/proj')"
  run --separate-stderr gateway 'agent stop proj git@host.example:org/proj'
  [[ "$(reply_field .result)" == '{"stopped":true,"outcome":"already-stopped"}' ]]
}

@test "stop: the repository argument is validated before any docker call" {
  local r
  for r in 'file:///etc/passwd' 'ext::sh' 'https://h/../x' 'https://user:pw@h/x' 'git@h:x;id'; do
    run --separate-stderr gateway "agent stop proj $r"
    assert_status 1
  done
  refute_called docker
}

@test "ping: advertises qualified-stop-v1 and long-running-v1" {
  run --separate-stderr gateway 'agent ping'
  assert_status 0
  [[ "$(reply_field '.result.capabilities | index("qualified-stop-v1") != null and index("long-running-v1") != null')" == true ]]
}

# --- busy -------------------------------------------------------------------------------------------------------

@test "busy: no container or a stopped one is [] without docker exec" {
  no_container
  run --separate-stderr gateway 'agent busy proj'
  assert_status 0
  [[ "$(reply_field .result)" == '[]' ]]
  inspect_as "$(container false)"
  run --separate-stderr gateway 'agent busy proj'
  [[ "$(reply_field .result)" == '[]' ]]
  refute_docker_verb exec
}

@test "busy: parseBusy keeps well-formed lines, trims, drops the rest" {
  inspect_as "$(container true)"
  fake_reply -o $'  123 45 R console  \n7 0 Python console\nnot a line\n-1 2 x\n8 x y\n9 1\n10 2 say "hi" \\ \xe2\x80\x94 ok\n\n11 3  \t' \
    -- docker exec
  run --separate-stderr gateway 'agent busy proj'
  assert_status 0
  [[ "$(reply_field .result)" == '[{"pid":123,"cpu":45,"what":"R console"},{"pid":7,"cpu":0,"what":"Python console"},{"pid":10,"cpu":2,"what":"say \"hi\" \\ — ok"}]' ]]
  assert_called docker exec --user analyst -- "$ID" fnkc-projects busy
}

@test "busy: execs the inspected container ID, never a container that took the name since (R157)" {
  inspect_as "$(container true)"
  fake_reply -o '666 99 someone else' -- docker exec --user analyst -- "$NAME"
  fake_reply -o '5 1 R console' -- docker exec --user analyst -- "$ID"
  run --separate-stderr gateway 'agent busy proj'
  assert_status 0
  [[ "$(reply_field .result)" == '[{"pid":5,"cpu":1,"what":"R console"}]' ]]
  assert_called docker exec --user analyst -- "$ID" fnkc-projects busy
  refute grep -qF -- "-- $NAME fnkc-projects" "$FAKE_DIR/calls.log"
}

@test "busy: a malformed inspected ID is refused, never exec'd (R157)" {
  local bad
  for bad in '' "$NAME" "${ID:1}" "${ID}0" '--privileged' "$(printf 'C%.0s' {1..64})" "${ID:1}"$'\n'; do
    inspect_as "$(container true '' alice proj "$bad")"
    run --separate-stderr gateway 'agent busy proj'
    assert_status 1
    [[ "$(reply_field .ok)" == false ]]
  done
  refute_docker_verb exec
}

@test "busy: a failing exec surfaces its last stderr line or exit code" {
  inspect_as "$(container true)"
  fake_reply -e $'first\nfnkc-projects: cannot read /proc\n' -s 1 -- docker exec
  run --separate-stderr gateway 'agent busy proj'
  assert_status 1
  [[ "$(reply_field .error)" == '"could not tell what runs in proj: fnkc-projects: cannot read /proc"' ]]
  fake_reply -s 3 -- docker exec
  rm -f -- "$FAKE_DIR/docker/exec/stderr"
  run --separate-stderr gateway 'agent busy proj'
  assert_status 1
  [[ "$(reply_field .error)" == '"could not tell what runs in proj: exit code 3"' ]]
}

@test "busy: Docker's own exec errors stay in the journal, not in the reply (R99)" {
  inspect_as "$(container true)"
  local code err
  for code in 125 126 127 1; do
    case "$code" in
      125) err='Error response from daemon: no such secret-125' ;;
      126) err='OCI runtime exec failed: /var/lib/docker/secret-126: permission denied' ;;
      127) err='OCI runtime exec failed: exec: "fnkc-projects": executable file not found secret-127' ;;
      1) err=$'some output\nError response from daemon: container secret-1 is not running' ;;
    esac
    fake_reply -e "$err" -s "$code" -- docker exec
    run --separate-stderr gateway 'agent busy proj'
    assert_status 1
    [[ "$(reply_field .error)" == "\"could not tell what runs in proj: docker failed with exit code $code (details in the server journal)\"" ]]
    [[ "$output" != *secret* && "$output" != *OCI* ]]
    journal_lines | tail -1 | grep -q "warnings=\"docker: .*secret-$code"
  done
  fake_reply -s 124 -- docker exec
  rm -f -- "$FAKE_DIR/docker/exec/stderr"
  run --separate-stderr gateway 'agent busy proj'
  [[ "$(reply_field .error)" == '"could not tell what runs in proj: operation timed out"' ]]
}

@test "busy: another user's container is refused, never exec'd" {
  inspect_as "$(container true '' bob)"
  run --separate-stderr gateway 'agent busy proj'
  assert_status 1
  [[ "$(reply_field .ok)" == false ]]
  refute_docker_verb exec
}

# --- keep -------------------------------------------------------------------------------------------------------

# within <iso> <seconds from now>: the time is that far ahead, give or take a minute.
within() {
  local t want
  t="$(date -u -d "$1" +%s)"
  want=$(($(date -u +%s) + $2))
  ((t >= want - 60 && t <= want + 60))
}

@test "keep: touches /run/fnkc-keep and answers now + 3 days" {
  inspect_as "$(container true)"
  fake_reply -- docker exec
  run --separate-stderr gateway 'agent keep proj'
  assert_status 0
  local until
  until="$(jq -r .result.until <<<"$output")"
  [[ "$until" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$ ]]
  within "$until" $((3 * 24 * 3600))
  assert_called docker exec -- "$ID" touch /run/fnkc-keep
  [[ -f "$LOCKS/project-alice-proj.kernel" ]]
}

@test "keep: idleCheckSeconds scales the period" {
  set_config '.idleCheckSeconds = 1'
  inspect_as "$(container true)"
  fake_reply -- docker exec
  run --separate-stderr gateway 'agent keep proj'
  assert_status 0
  within "$(jq -r .result.until <<<"$output")" 4320
}

@test "keep: a project that does not run is an error" {
  no_container
  run --separate-stderr gateway 'agent keep proj'
  assert_status 1
  [[ "$(reply_field .error)" == '"proj is not running"' ]]
  inspect_as "$(container false)"
  run --separate-stderr gateway 'agent keep proj'
  [[ "$(reply_field .error)" == '"proj is not running"' ]]
  refute_docker_verb exec
}

@test "keep: touches the inspected container ID, never a container that took the name since (R179)" {
  inspect_as "$(container true)"
  fake_reply -s 1 -- docker exec -- "$NAME"
  fake_reply -- docker exec -- "$ID"
  run --separate-stderr gateway 'agent keep proj'
  assert_status 0
  assert_called docker exec -- "$ID" touch /run/fnkc-keep
  refute grep -qF -- "-- $NAME touch" "$FAKE_DIR/calls.log"
}

@test "keep: a malformed inspected ID is refused, never exec'd (R179)" {
  local bad
  for bad in '' "$NAME" "${ID:1}" "${ID}0" '--privileged' "$(printf 'C%.0s' {1..64})" "${ID:1}"$'\n'; do
    inspect_as "$(container true '' alice proj "$bad")"
    run --separate-stderr gateway 'agent keep proj'
    assert_status 1
    [[ "$(reply_field .ok)" == false ]]
    [[ "$(reply_field 'has("result")')" == false ]]
  done
  refute_docker_verb exec
}

@test "keep: a failing exec is an error; another user's container is never touched" {
  inspect_as "$(container true)"
  fake_reply -e 'Error response from daemon: container is restarting' -s 1 -- docker exec
  run --separate-stderr gateway 'agent keep proj'
  assert_status 1
  [[ "$(reply_field 'has("result")')" == false ]]
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(container true '' bob)"
  run --separate-stderr gateway 'agent keep proj'
  assert_status 1
  refute_docker_verb exec
}
