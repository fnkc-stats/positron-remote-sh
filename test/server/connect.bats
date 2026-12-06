#!/usr/bin/env bats
# server/requests/connect.sh: ownership, running and provenance checks before the stream, the docker exec stream
# itself (sshd -i), failures of docker, and the key recheck that ends an open stream.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  ID=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  IMAGE="ghcr.io/fnkc-stats/r-env@sha256:$(printf '1%.0s' {1..64})"
  MARK="$IMAGE|fnkc-stats/positron-remote|.github/workflows/positron.yml"
}

# container <name> <labels-json> [running] [env-json]: `docker container inspect` output for one container.
container() {
  jq -cn --arg id "$ID" --arg n "/$1" --argjson l "$2" --argjson r "${3:-true}" \
    --argjson e "${4:-[\"FNKC_IMAGE_DIGEST=$IMAGE\"]}" \
    '[{Id: $id, Name: $n, Config: {Labels: $l, Env: $e}, State: {Running: $r}}]'
}

# labels [provenance]: alice's project p, with the given provenance mark (default: the current one; "" for none).
labels() {
  local mark="${1-$MARK}"
  jq -cn --arg m "$mark" '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "p"}
    + (if $m == "" then {} else {"fnkcsh.provenance": $m} end)'
}

# inspect_reply <json>: the answer of `docker container inspect -- fnkcsh-alice-p`, replacing any earlier one.
inspect_reply() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/fnkcsh-alice-p"
  fake_reply -o "$1" -- docker container inspect -- fnkcsh-alice-p
}

# refute_exec: no `docker exec` was run.
refute_exec() {
  refute grep -q '^docker exec ' -- "$FAKE_DIR/calls.log"
}

# exec_runs <body>: the fake `docker exec` runs <body> (fixed test code) with the request's stdin and stdout.
exec_runs() {
  local d
  d="$(fake_dir docker exec)"
  printf '#!/usr/bin/env bash\n%s\n' "$1" >"$d/run"
  chmod +x -- "$d/run"
}

@test "connect: the stream is sshd -i in the owned container, by its ID, stdin and stdout raw" {
  inspect_reply "$(container fnkcsh-alice-p "$(labels)")"
  exec_runs 'printf "SSH-2.0-sshd\n"; cat'
  run --separate-stderr gateway 'agent connect p' <<<'SSH-2.0-client'
  assert_status 0
  [[ "$output" == $'SSH-2.0-sshd\nSSH-2.0-client' ]]
  [[ -z "$stderr" ]]
  assert_called docker exec -i --user root -- "$ID" /usr/sbin/sshd -i
  [[ "$(journal_lines)" =~ user.info\ user=alice\ .*command=connect\ project=p\ .*result=ok ]]
}

@test "connect: absent or stopped container is refused before any exec" {
  fake_reply -s 1 -e 'Error: No such object: fnkcsh-alice-p' -- docker container inspect -- fnkcsh-alice-p
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == "Error: project 'p' is not running; reopen it from Positron and try again" ]]

  inspect_reply "$(container fnkcsh-alice-p "$(labels)" false)"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == "Error: project 'p' is not running; reopen it from Positron and try again" ]]
  [[ "$(journal_lines)" =~ user.warning\ .*command=connect\ project=p\ .*result=error\ error="\"project 'p' is not running; reopen it from Positron and try again\"" ]]
  refute_exec
}

@test "connect: another user's or project's container under the name is refused (label spoofing)" {
  local l
  for l in '{"fnkcsh.managed":"1","fnkcsh.user":"bob","fnkcsh.project":"p"}' \
    '{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"p.b"}' \
    '{"fnkc.managed":"1","fnkc.user":"alice","fnkc.project":"p"}' \
    '{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"p","fnkcsh.restore":"x"}'; do
    inspect_reply "$(container fnkcsh-alice-p "$l")"
    run --separate-stderr gateway 'agent connect p'
    [[ "$status" -eq 1 && "$stderr" == 'Error: refusing container not owned by this user/project: fnkcsh-alice-p' ]]
  done
  # docker answering another object for the name (ID prefix, renamed)
  inspect_reply "$(container fnkcsh-alice-pp "$(labels)")"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == 'Error: refusing container not owned by this user/project: fnkcsh-alice-p' ]]
  refute_exec
}

@test "connect: hostile project names never reach docker" {
  local p
  for p in '-p' '../p' 'p;id' '$(id)' 'p q' "$(printf 'p\xd0\xb0')" "$(printf 'a%.0s' {1..64})"; do
    run --separate-stderr gateway "agent connect $p"
    [[ "$status" -eq 1 && -z "$output" ]]
  done
  refute_called docker
}

@test "connect: requireProvenance needs the current verified-image mark" {
  local msg='Error: project has no current verified-image mark; stop and reopen it to verify provenance'
  exec_runs 'true'
  # no mark, a mark under another policy, a mark of another image, no FNKC_IMAGE_DIGEST
  inspect_reply "$(container fnkcsh-alice-p "$(labels '')")"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == "$msg" ]]
  inspect_reply "$(container fnkcsh-alice-p "$(labels "$IMAGE|someone/else|.github/workflows/positron.yml")")"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == "$msg" ]]
  inspect_reply "$(container fnkcsh-alice-p "$(labels "${IMAGE%1}2|fnkc-stats/positron-remote|.github/workflows/positron.yml")")"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == "$msg" ]]
  inspect_reply "$(container fnkcsh-alice-p "$(labels)" true '["PATH=/usr/bin"]')"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == "$msg" ]]
  refute_exec

  # the host's own provenance policy is what the mark must name
  jq '.provenanceRepository = "someone/else"' "$GW_CONFIG" >"$GW_CONFIG.new" && mv "$GW_CONFIG.new" "$GW_CONFIG"
  inspect_reply "$(container fnkcsh-alice-p "$(labels "$IMAGE|someone/else|.github/workflows/positron.yml")")"
  run --separate-stderr gateway 'agent connect p'
  assert_status 0

  # without requireProvenance no mark is needed
  jq '.requireProvenance = false' "$GW_CONFIG" >"$GW_CONFIG.new" && mv "$GW_CONFIG.new" "$GW_CONFIG"
  inspect_reply "$(container fnkcsh-alice-p "$(labels '')")"
  run --separate-stderr gateway 'agent connect p'
  assert_status 0
}

@test "connect: docker failures surface; sshd's own exit status ends the stream normally" {
  inspect_reply "$(container fnkcsh-alice-p "$(labels)")"
  local rc
  for rc in 125 126 127; do
    exec_runs "echo 'Error response from daemon: container is not running' >&2; exit $rc"
    run --separate-stderr gateway 'agent connect p'
    [[ "$status" -eq 1 && -z "$output" ]]
    [[ "$stderr" == *"Error response from daemon: container is not running"* ]]
    [[ "$stderr" == *"Error: cannot reach the project's sshd (docker exec status $rc)" ]]
  done
  for rc in 0 1 255; do
    exec_runs "exit $rc"
    run --separate-stderr gateway 'agent connect p'
    assert_status 0
  done
}

@test "connect: a failing inspect surfaces and nothing is exec'd" {
  fake_reply -s 1 -e 'Cannot connect to the Docker daemon' -- docker container inspect -- fnkcsh-alice-p
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == *'docker failed with exit code 1 (details in the server journal)'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Cannot connect to the Docker daemon'
  inspect_reply "$(container fnkcsh-alice-p "$(labels)" | jq -c '.[0].Id = "abc"')"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == *'unexpected ID from docker'* ]]
  refute_exec
}

@test "connect: a key gone at the start is refused" {
  rm -- "$GW_KEYS/alice.pub"
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 1 && "$stderr" == "Error: no SSH key for user 'alice' on this host" ]]
  refute_called docker
}

# direct <project>: the request file as serve.sh runs it, with a 1 s key recheck (serve never passes that variable on).
direct() {
  REQ="$BATS_TEST_TMPDIR/req"
  mkdir -p -- "$REQ"
  env -i PATH="$GW_PATH" FNKC_ROOT="$GW" FNKC_LIB="$GW/lib" FNKC_REQ_DIR="$REQ" FNKC_USER=alice FNKC_REQUEST=connect \
    FNKC_VERSION=0 FNKC_AGENT_CONFIG="$GW_CONFIG" FNKC_KEYS_DIR="$GW_KEYS" FNKC_REQUIRE_PROVENANCE=true \
    FNKC_TRUSTED_ROOT_FILE="$GW_ROOT_FILE" FNKC_STDIN_FILE='' FNKC_LOG=stderr FNKC_CONNECT_RECHECK_SECONDS=1 \
    HOME="$BATS_TEST_TMPDIR" "$BASH" -- "$GW/requests/connect.sh" "$@"
}

@test "connect: removing or changing the key ends an open stream" {
  inspect_reply "$(container fnkcsh-alice-p "$(labels)")"
  exec_runs 'exec sleep 30'
  local start key_change_pid
  for change in remove replace; do
    rm -f -- "$BATS_TEST_TMPDIR/req/error"
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOfakeKeyForTestsOnly alice@laptop\n' >"$GW_KEYS/alice.pub"
    (
      sleep 2
      if [[ "$change" == remove ]]; then
        rm -- "$GW_KEYS/alice.pub"
      else
        printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyForTestsOnly x\n' >"$GW_KEYS/alice.pub"
      fi
    ) &
    key_change_pid=$!
    start=$SECONDS
    run --separate-stderr direct p </dev/null
    wait "$key_change_pid"
    assert_status 1
    ((SECONDS - start < 10))
    [[ "$(jq -r .error "$BATS_TEST_TMPDIR/req/error")" == "the SSH key of user 'alice' was removed or changed; connection closed" ]]
  done
}

@test "connect: the stream outlives key rechecks while the key stays" {
  inspect_reply "$(container fnkcsh-alice-p "$(labels)")"
  exec_runs 'sleep 3; cat'
  run --separate-stderr direct p <<<'still here'
  assert_status 0
  [[ "$output" == 'still here' ]]
}
