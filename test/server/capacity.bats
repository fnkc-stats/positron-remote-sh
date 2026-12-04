#!/usr/bin/env bats
# server/lib/capacity.sh: memory sizes and admission (quota, capacity) under the host lock.

setup() {
  load '../helpers/common'
  setup_fakes
  export FNKC_LOG=stderr
  export FNKC_LOCK_DIR="$BATS_TEST_TMPDIR/locks"
  export AGENT_JSON="$BATS_TEST_TMPDIR/agent.json"
  printf '{"keysDir": "/k", "limits": {"memory": "4g"}}\n' >"$AGENT_JSON"
}

G=1073741824

# admit <user> <host memory> [no-lock]: capacity_admit as a start would call it, with fail_code as request.sh has it
# (prints the code and the message).
admit() {
  bash -c '
    source "$FNKC_LIB/config.sh"
    config_require "$AGENT_JSON" /home/x
    source "$FNKC_LIB/lock.sh"
    source "$FNKC_LIB/capacity.sh"
    refuse() { [[ "$1" == --code ]] || die "$@"; printf "code=%s: %s\n" "$2" "$3"; exit 1; }
    [[ "${3-}" == no-lock ]] || lock_acquire host
    capacity_admit "$1" "$2"
    echo admitted' admit "$@"
}

# config <jq program>: edit agent.json (fixed test programs).
config() {
  local t
  t="$(jq "$1" "$AGENT_JSON")"
  printf '%s\n' "$t" >"$AGENT_JSON"
}

# ctr <name> <running> <memory> [user] [project]: one container as docker inspect prints it.
ctr() {
  jq -cn --arg n "/$1" --argjson r "$2" --argjson m "$3" --arg u "${4-}" --arg p "${5-}" '
    {Name: $n, State: {Running: $r}, HostConfig: {Memory: $m},
     Config: {Labels: (if $u == "" then null else {"fnkcsh.managed": "1", "fnkcsh.user": $u, "fnkcsh.project": $p} end)}}'
}

# host_containers <json objects...>: docker ps and inspect answer with these.
host_containers() {
  local ids="" i=0
  for _ in "$@"; do
    i=$((i + 1))
    ids+="$(printf "%064x" "$i")"$'\n'
  done
  fake_reply -o "${ids%$'\n'}" -- docker ps
  fake_reply -o "$(jq -cs . <<<"$(printf '%s\n' "$@")")" -- docker container inspect
}

@test "memory_bytes: units and refusals" {
  run bash -c 'source "$FNKC_LIB/capacity.sh"; memory_bytes 4g; memory_bytes 512M; memory_bytes 2k; memory_bytes 7'
  assert_status 0
  [ "$output" = "$((4 * G))"$'\n'"$((512 * 1048576))"$'\n2048\n7' ]
  local bad
  for bad in '' 4x -4g 1.5g 4gb ' 4g' $'4g\n' 9999999999999g 1234567890123456; do
    run bash -c 'source "$FNKC_LIB/capacity.sh"; memory_bytes "$1"' x "$bad"
    assert_status 1
  done
}

@test "admit: room on the host and in the user's budget" {
  host_containers "$(ctr fnkcsh-alice-a true $((4 * G)) alice a)" "$(ctr other false 0)"
  run admit alice $((32 * G))
  assert_status 0
  [ "$output" = admitted ]
  assert_called docker ps -aq --no-trunc
  [[ "$(fake_calls docker | tail -1)" == "docker container inspect -- $(printf '%064x' 1) $(printf '%064x' 2)" ]]
}

@test "admit: no containers at all" {
  fake_reply -o '' -- docker ps
  run admit alice $((8 * G))
  assert_status 0
  refute_called 'docker container'
}

@test "admit: maxProjectsPerUser 0 is capacity, before anything else" {
  config '.maxProjectsPerUser = 0'
  host_containers "$(ctr fnkcsh-alice-a true $((4 * G)) alice a)" "$(ctr fnkcsh-alice-b true $((4 * G)) alice b)"
  run admit alice $((32 * G))
  assert_status 1
  [ "$output" = 'code=capacity: this host admits no project starts at the moment (maxProjectsPerUser is 0); ask the administrator' ]
}

@test "admit: project quota names the running projects, sorted; stopped and other users' do not count" {
  host_containers "$(ctr fnkcsh-alice-zz true $G alice zz)" "$(ctr fnkcsh-alice-b.1 true $G alice b.1)" \
    "$(ctr fnkcsh-alice-c false $G alice c)" "$(ctr fnkcsh-bob-a true $G bob a)"
  run admit alice $((64 * G))
  assert_status 1
  [ "$output" = 'code=quota: concurrent project quota reached (2): stop another project (running: b.1, zz)' ]
  # a project label outside names.sh's pattern counts but is never named
  host_containers "$(ctr fnkcsh-alice-zz true $G alice zz)" "$(ctr x true $G alice '../x')"
  run admit alice $((64 * G))
  assert_status 1
  [ "$output" = 'code=quota: concurrent project quota reached (2): stop another project (running: zz)' ]
  run admit bob $((64 * G))
  assert_status 0
}

@test "admit: per-user memory budget" {
  config '.maxMemoryPerUser = "6g"'
  host_containers "$(ctr fnkcsh-alice-a true $((3 * G)) alice a)"
  run admit alice $((64 * G))
  assert_status 1
  [ "$output" = 'code=quota: per-user memory budget exceeded' ]
  config '.maxMemoryPerUser = "7g"'
  run admit alice $((64 * G))
  assert_status 0
}

@test "admit: host exhausted by running containers" {
  host_containers "$(ctr fnkcsh-bob-a true $((4 * G)) bob a)" "$(ctr x true $((3 * G)))"
  run admit alice $((12 * G))
  assert_status 1
  [ "$output" = 'code=capacity: host capacity reserved or exhausted: running containers already use 7.0g of 10.0g; stop another workload' ]
  run admit alice $((13 * G))
  assert_status 0
}

@test "admit: a container without a memory limit counts as the whole host and is named" {
  host_containers "$(ctr db true 0)" "$(ctr 'we$(ird)' true null)"
  run admit alice $((64 * G))
  assert_status 1
  [ "$output" = 'code=capacity: host capacity reserved or exhausted: running containers without a memory limit count as the whole host: db, ?; stop them or give them --memory' ]
}

@test "admit: a host smaller than reserve plus one project" {
  fake_reply -o '' -- docker ps
  run admit alice $((5 * G))
  assert_status 1
  [ "$output" = 'code=capacity: host capacity reserved or exhausted: the host has 5.0g with 2g reserved, less than the 4g a project needs; lower limits.memory or reserveMemory' ]
}

@test "admit: only under the host lock" {
  run admit alice $((64 * G)) no-lock
  assert_status 1
  assert_output_contains 'the host lock is not held'
  refute_called docker
}

@test "admit: docker failures surface, containers gone meanwhile are skipped" {
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker ps
  run admit alice $((64 * G))
  assert_status 1
  assert_output_contains 'docker ps: Cannot connect to the Docker daemon'

  fake_reply -o "$(printf '%064x' 1)" -s 0 -- docker ps
  fake_reply -o '[]' -e 'Error: No such container: x' -s 1 -- docker container inspect
  run admit alice $((64 * G))
  assert_status 0

  fake_reply -o '' -e 'permission denied' -s 1 -- docker container inspect
  run admit alice $((64 * G))
  assert_status 1
  assert_output_contains 'cannot inspect containers: permission denied'

  fake_reply -o 'not json' -s 0 -- docker container inspect
  rm -f -- "$FAKE_DIR/docker/container/inspect/stderr"
  run admit alice $((64 * G))
  assert_status 1
  assert_output_contains 'unexpected output from docker'
}

@test "admit: hostile ids from docker ps are refused before inspect" {
  fake_reply -o '--format=x' -- docker ps
  run admit alice $((64 * G))
  assert_status 1
  assert_output_contains 'unexpected container id'
  refute_called 'docker container'
}
