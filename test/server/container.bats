#!/usr/bin/env bats
# server/lib/container.sh: create arguments, host and image checks, volumes, network, docker create, script copy.

setup() {
  load '../helpers/common'
  setup_fakes
  export FNKC_LOG=stderr
  export AGENT_JSON="$BATS_TEST_TMPDIR/agent.json"
  printf '%s\n' '{"keysDir": "/k", "idleMinutes": 30, "idleCheckSeconds": 5, "extraHosts": {"gitea.example": "10.0.0.5"}}' \
    >"$AGENT_JSON"
}

IMG="ghcr.io/fnkc-stats/r-env@sha256:$(printf 'a%.0s' {1..64})"
IMG_ID="sha256:$(printf 'b%.0s' {1..64})"
NET_ID="$(printf 'c%.0s' {1..64})"
CTR_ID="$(printf 'd%.0s' {1..64})"
SETUP="$(printf 'e%.0s' {1..64})"
REV="$(printf '1%.0s' {1..40})"
COMMIT="$(printf '2%.0s' {1..40})"
KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample alice@laptop'
REPO='ssh://git@gitea.example/team/a.b.git'
EXT='fnkcsh-ext-alice-a.b-x64-0123456789ab'

# lib <body> [arg...]: run <body> (fixed test code, never input) after loading the settings and container.sh.
lib() {
  local body="$1"
  shift
  bash -c "source \"\$FNKC_LIB/config.sh\"; config_require \"\$AGENT_JSON\" /home/x
    source \"\$FNKC_LIB/container.sh\"; $body" lib "$@"
}

# args <create_args arguments...>: CREATE_ARGS, one per line.
args() {
  lib 'create_args "$@"; printf "%s\n" "${CREATE_ARGS[@]}"' "$@"
}

config() {
  local t
  t="$(jq "$1" "$AGENT_JSON")"
  printf '%s\n' "$t" >"$AGENT_JSON"
}

# vol <name> <labels-json>: one volume as docker volume inspect prints it.
vol() { jq -cn --arg n "$1" --argjson l "$2" '[{Name: $n, Labels: $l}]'; }
L='{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"a.b"}'

@test "create_args: the exact docker create argv with every hardening flag" {
  run args alice a.b "$REPO" "$IMG" x64 "$KEY" "$EXT" 16
  assert_status 0
  local -a want=(create --name fnkcsh-alice-a.b --hostname a-b
    --label fnkcsh.managed=1 --label fnkcsh.user=alice --label fnkcsh.project=a.b
    --label "fnkcsh.repository=$REPO" --restart no --platform linux/amd64
    --label "fnkcsh.provenance=$IMG|fnkc-stats/positron-remote|.github/workflows/positron.yml"
    --network fnkcsh-alice-a.b-net --add-host gitea.example:10.0.0.5
    --log-driver json-file --log-opt max-size=10m --log-opt max-file=3
    -e "SSH_PUBLIC_KEY=$KEY" -e FNKC_PROJECT=a.b -e "FNKC_IMAGE_DIGEST=$IMG" -e FNKC_IDLE_MINUTES=30
    -e FNKC_CRAN_MIRROR=https://mirror.truenetwork.ru/CRAN/ -e OMP_NUM_THREADS=2 -e OPENBLAS_NUM_THREADS=1
    -e FNKC_IDLE_INTERVAL=5 -e FNKC_BUSY_NOTICE_MINUTES=1440 -e FNKC_BUSY_STOP_MINUTES=4320
    -v fnkcsh-alice-a.b-project:/home/analyst/a.b -v fnkcsh-alice-a.b-data:/home/analyst/.positron-server/data
    -v fnkcsh-alice-a.b-library:/home/analyst/.fnkc-library -v "$EXT:/home/analyst/.positron-server/extensions"
    --memory 4g --memory-swap 4g --cpus 2 --pids-limit 512 --ulimit core=0 --cap-drop ALL
    --cap-add AUDIT_WRITE --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add KILL
    --cap-add NET_BIND_SERVICE --cap-add SETGID --cap-add SETUID --cap-add SYS_CHROOT
    --security-opt no-new-privileges --init --entrypoint /usr/local/bin/fnkc-entrypoint -- "$IMG")
  [ "$output" = "$(printf '%s\n' "${want[@]}")" ]
  refute_called docker
}

@test "create_args: every -e value it sets passes the entrypoint's own checks (contract)" {
  run args alice a.b "$REPO" "$IMG" x64 "$KEY" "$EXT" 16
  assert_status 0
  local -a env=()
  local prev='' a
  while IFS= read -r a; do
    [[ "$prev" != -e ]] || env+=("$a")
    prev="$a"
  done <<<"$output"
  [[ " ${env[*]} " == *" FNKC_IMAGE_DIGEST=$IMG "* && " ${env[*]} " == *" SSH_PUBLIC_KEY=$KEY "* ]]
  run env -i PATH="$PATH" "${env[@]}" bash -c 'source "$1"; check_env' contract "$REPO_ROOT/container/entrypoint.sh"
  assert_status 0
  [ -z "$output" ]
}

@test "create_args: no provenance mark without requireProvenance; cpus capped by the host; arm64" {
  config '.requireProvenance = false | .extraHosts = {} | del(.idleCheckSeconds) | .limits = {cpus: "4.50", memory: "8g", pids: 64}'
  run args alice a.b "$REPO" "$IMG" arm64 "$KEY" "$EXT" 16
  assert_status 0
  [[ "$output" != *fnkcsh.provenance* && "$output" != *--add-host* && "$output" != *FNKC_IDLE_INTERVAL* ]]
  [[ "$output" == *$'--platform\nlinux/arm64\n'* ]]
  [[ "$output" == *$'--cpus\n4.5\n'* && "$output" == *$'OMP_NUM_THREADS=4\n'* ]]
  [[ "$output" == *$'--memory\n8g\n--memory-swap\n8g\n'* && "$output" == *$'--pids-limit\n64\n'* ]]
  run args alice a.b "$REPO" "$IMG" arm64 "$KEY" "$EXT" 2
  [[ "$output" == *$'--cpus\n2\n'* && "$output" == *$'OMP_NUM_THREADS=2\n'* ]]
  config '.limits.cpus = "0.50"'
  run args alice a.b "$REPO" "$IMG" arm64 "$KEY" "$EXT" 2
  [[ "$output" == *$'--cpus\n0.5\n'* && "$output" == *$'OMP_NUM_THREADS=1\n'* ]]
  config '.limits.cpus = "007"'
  run args alice a.b "$REPO" "$IMG" arm64 "$KEY" "$EXT" 8
  [[ "$output" == *$'--cpus\n7\n'* ]]
}

@test "create_args: hostile or mismatched values are refused before anything runs" {
  local -a bad
  local i
  bad=(
    "bob\$x a.b $REPO $IMG x64 KEY $EXT 4"
    "alice -a $REPO $IMG x64 KEY $EXT 4"
    "alice a.b ssh://h/x;id $IMG x64 KEY $EXT 4"
    "alice a.b $REPO/ $IMG x64 KEY $EXT 4"
    "alice a.b $REPO ghcr.io/fnkc-stats/r-env:latest x64 KEY $EXT 4"
    "alice a.b $REPO $IMG amd64 KEY $EXT 4"
    "alice a.b $REPO $IMG x64 KEY fnkcsh-ext-alice-a-x64-0123456789ab 4"
    "alice a.b $REPO $IMG x64 KEY fnkcsh-alice-a.b-data 4"
    "alice a.b $REPO $IMG x64 KEY $EXT 0"
    "alice a.b $REPO $IMG x64 KEY $EXT -4"
  )
  for i in "${bad[@]}"; do
    # shellcheck disable=SC2086 # word splitting of the fixed test rows
    set -- $i
    run args "$1" "$2" "$3" "$4" "$5" "$KEY" "$7" "$8"
    assert_status 1
  done
  run args alice a.b "$REPO" "$IMG" x64 $'ssh-ed25519 AAAA x\n-e FOO=1' "$EXT" 4
  assert_status 1
  assert_output_contains 'not an SSH public key'
  run args alice a.b "$REPO" "$IMG" x64 'ssh-dss AAAA' "$EXT" 4
  assert_status 1
  refute_called docker
}

@test "hostname_of: letters, digits and dashes, at most 63, never empty" {
  run lib 'hostname_of a.b; hostname_of _x_; hostname_of ___; hostname_of "$1"' "$(printf 'p%.0s' {1..70})"
  [ "$output" = "a-b"$'\n'"x"$'\n'"project"$'\n'"$(printf 'p%.0s' {1..63})" ]
}

@test "container_host: architecture, CPUs and memory from docker info" {
  fake_reply -o 'x86_64 8 33554432000' -- docker info
  run lib 'container_host; echo "$HOST_ARCH $HOST_CPUS $HOST_MEMORY"'
  [ "$output" = 'x64 8 33554432000' ]
  assert_called docker info --format '{{.Architecture}} {{.NCPU}} {{.MemTotal}}'
  fake_reply -o 'aarch64 2 1000' -- docker info
  run lib 'container_host; echo "$HOST_ARCH"'
  [ "$output" = arm64 ]
  fake_reply -o 's390x 2 1000' -- docker info
  run lib container_host
  assert_status 1
  assert_output_contains 'unsupported host architecture: s390x'
  fake_reply -o 'amd64 0 1000' -- docker info
  run lib container_host
  assert_output_contains 'cannot determine host capacity'
  fake_reply -o 'amd64 2 $(id)' -- docker info
  run lib container_host
  assert_status 1
  fake_reply -o '' -e 'Cannot connect to the Docker daemon' -s 1 -- docker info
  run lib container_host
  assert_status 1
  assert_output_contains 'docker info: Cannot connect to the Docker daemon'
}

@test "image_arch and check_positron" {
  local img
  img="$(jq -cn --arg c "$COMMIT" '[{Architecture: "amd64", Config: {Labels: {"positron.version": "2026.07.1-5", "positron.commit": $c}}}]')"
  run lib 'image_arch "$1"; check_positron "$1" "$2" 2026.07.1-5 "$3" && echo ok' "$img" "$IMG" "$COMMIT"
  [ "$output" = $'x64\nok' ]
  run lib 'check_positron "$1" "$2" 2026.08.0-1 "$3"' "$img" "$IMG" "$REV"
  assert_status 1
  assert_output_contains "built for Positron 2026.07.1-5, but this computer has Positron 2026.08.0-1. Install Positron 2026.07.1-5"
  run lib 'check_positron "$1" "$2" 2026.07.1-5 "$3"' "$img" "$IMG" "$REV"
  assert_output_contains "built for Positron 2026.07.1-5 (${COMMIT:0:12}), but this computer has Positron 2026.07.1-5 (${REV:0:12})"
  run lib 'check_positron "$1" "$2" 2026.07.1-5 "$3"' '[{"Architecture":"amd64","Config":{"Labels":null}}]' "$IMG" "$REV"
  assert_output_contains "$IMG has no Positron server (no positron.commit label)"
  run lib 'image_arch "$1"' '[{"Architecture":"riscv64"}]'
  assert_status 1
  assert_output_contains 'unsupported image architecture: riscv64'
}

@test "ensure_volumes: missing ones created with the project's labels, owned ones kept" {
  fake_reply -s 1 -e 'Error: No such volume: fnkcsh-alice-a.b-project' -n 1 -- docker volume inspect
  fake_reply -o "$(vol fnkcsh-alice-a.b-project "$L")" -n 2 -- docker volume inspect
  fake_reply -o "$(vol "$EXT" "$L")" -n 3 -- docker volume inspect
  fake_reply -o fnkcsh-alice-a.b-project -- docker volume create
  run lib 'ensure_volumes alice a.b fnkcsh-alice-a.b-project "$1"' "$EXT"
  assert_status 0
  assert_called docker volume create --label fnkcsh.managed=1 --label fnkcsh.user=alice --label fnkcsh.project=a.b \
    -- fnkcsh-alice-a.b-project
  [ "$(fake_calls docker | grep -c 'volume create')" = 1 ]
}

@test "ensure_volumes: restored archives, foreign volumes and foreign names are refused" {
  fake_reply -o "$(vol fnkcsh-alice-a.b-data '{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"a.b","fnkcsh.restore":"x"}')" \
    -- docker volume inspect
  run lib 'ensure_volumes alice a.b fnkcsh-alice-a.b-data'
  assert_status 1
  assert_output_contains 'refusing volume fnkcsh-alice-a.b-data: it holds a restored archive (label fnkcsh.restore)'
  fake_reply -o "$(vol fnkcsh-alice-a.b-data '{"fnkcsh.managed":"1","fnkcsh.user":"bob","fnkcsh.project":"a.b"}')" \
    -- docker volume inspect
  run lib 'ensure_volumes alice a.b fnkcsh-alice-a.b-data'
  assert_status 1
  assert_output_contains 'refusing volume not owned by this user/project: fnkcsh-alice-a.b-data'
  : >"$FAKE_DIR/calls.log"
  run lib 'ensure_volumes alice a.b fnkcsh-alice-a-data'
  assert_status 1
  run lib 'ensure_volumes alice a fnkc-alice-a-data'
  assert_status 1
  refute_called docker
  fake_reply -e 'permission denied' -s 1 -- docker volume inspect
  run lib 'ensure_volumes alice a.b fnkcsh-alice-a.b-data'
  assert_status 1
  assert_output_contains 'cannot inspect volume: permission denied'
  refute_called 'docker volume create'
}

@test "ensure_network: missing (Docker 28 wording), created with managed, user and project labels; the inspected ID is printed" {
  local net
  net="$(jq -cn --arg id "$NET_ID" --argjson l "$L" '[{Id: $id, Name: "fnkcsh-alice-a.b-net", Labels: $l}]')"
  fake_reply -e 'Error response from daemon: network fnkcsh-alice-a.b-net not found' -s 1 -n 1 -- docker network inspect
  fake_reply -o "$net" -n 2 -- docker network inspect
  fake_reply -o "$NET_ID" -- docker network create
  run lib 'ensure_network alice a.b'
  assert_status 0
  [ "$output" = "$NET_ID" ]
  assert_called docker network create --label fnkcsh.managed=1 --label fnkcsh.user=alice --label fnkcsh.project=a.b \
    -- fnkcsh-alice-a.b-net
}

@test "ensure_network: an owned network is reused, a foreign one refused, failures surface" {
  fake_reply -o "$(jq -cn --arg id "$NET_ID" --argjson l "$L" '[{Id: $id, Name: "fnkcsh-alice-a.b-net", Labels: $l}]')" \
    -- docker network inspect
  run lib 'ensure_network alice a.b'
  [ "$output" = "$NET_ID" ]
  refute_called 'docker network create'
  fake_reply -o "$(jq -cn --arg id "$NET_ID" '[{Id: $id, Name: "fnkcsh-alice-a.b-net", Labels: {"fnkcsh.managed": "1"}}]')" \
    -- docker network inspect
  run lib 'ensure_network alice a.b'
  assert_status 1
  assert_output_contains 'refusing network not owned by this user/project: fnkcsh-alice-a.b-net'
  fake_reply -o '[{"Id":"x;y","Name":"fnkcsh-alice-a.b-net","Labels":{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"a.b"}}]' \
    -- docker network inspect
  run lib 'ensure_network alice a.b'
  assert_status 1
  assert_output_contains 'cannot inspect network'
  fake_reply -o '' -e 'Error response from daemon: network fnkcsh-alice-a.b-net not found' -s 1 -- docker network inspect
  fake_reply -o '' -e 'pool overlaps' -s 1 -- docker network create
  run lib 'ensure_network alice a.b'
  assert_status 1
  assert_output_contains 'docker network create: pool overlaps'
  refute_called 'docker create'
}

@test "ensure_network: used-up address pools (both Docker wordings) are a capacity refusal that names the setting" {
  local why
  for why in 'Error response from daemon: all predefined address pools have been fully subnetted' \
    'Error response from daemon: could not find an available, non-overlapping IPv4 address pool among the defaults to assign to the network'; do
    fake_reply -o '' -e 'Error response from daemon: network fnkcsh-alice-a.b-net not found' -s 1 -- docker network inspect
    fake_reply -o '' -e "$why" -s 1 -- docker network create
    run lib 'ensure_network alice a.b'
    assert_status 1
    assert_output_contains 'host capacity reserved or exhausted: Docker has no free address range'
    assert_output_contains 'default-address-pools'
    refute_called 'docker create'
  done
}

@test "create_container: setup and revision labels, the image and network IDs instead of names" {
  fake_reply -o "$CTR_ID" -- docker create
  run lib 'create_args alice a.b "$1" "$2" x64 "$3" "$4" 16; create_container "$5" "$6" "$7" "$8"' \
    "$REPO" "$IMG" "$KEY" "$EXT" "$SETUP" "$REV" "$IMG_ID" "$NET_ID"
  assert_status 0
  [ "$output" = "$CTR_ID" ]
  local line
  line="$(fake_calls docker)"
  [[ "$line" == "docker create --label fnkcsh.setup=$SETUP --label fnkcsh.revision=$REV --name fnkcsh-alice-a.b "* ]]
  [[ "$line" == *" --network $NET_ID --add-host "* && "$line" != *" -p "* ]]
  [[ "$line" == *" --entrypoint /usr/local/bin/fnkc-entrypoint -- $IMG_ID" ]]
  [[ "$line" == *"FNKC_IMAGE_DIGEST=$IMG "* && "$line" != *"-net "* ]]
}

@test "create_container: bad IDs refused, docker failures and odd output surface" {
  run lib 'create_container "$1" "$2" "$3" "$4"' "$SETUP" "$REV" "$IMG_ID" "$NET_ID"
  assert_status 1
  assert_output_contains 'create_args first'
  run lib 'create_args alice a.b "$1" "$2" x64 "$3" "$4" 16; create_container "$5" "$6" "$7" "$8"' \
    "$REPO" "$IMG" "$KEY" "$EXT" "$SETUP" "$REV" "$IMG" "$NET_ID"
  assert_status 1
  run lib 'create_args alice a.b "$1" "$2" x64 "$3" "$4" 16; create_container "$5" "$6" "$7" "$8"' \
    "$REPO" "$IMG" "$KEY" "$EXT" "$SETUP" "$REV" "$IMG_ID" fnkcsh-alice-a.b-net
  assert_status 1
  refute_called docker
  fake_reply -e 'Conflict. The container name is already in use' -s 1 -- docker create
  run lib 'create_args alice a.b "$1" "$2" x64 "$3" "$4" 16; create_container "$5" "$6" "$7" "$8"' \
    "$REPO" "$IMG" "$KEY" "$EXT" "$SETUP" "$REV" "$IMG_ID" "$NET_ID"
  assert_status 1
  assert_output_contains 'Conflict. The container name is already in use'
  fake_reply -o 'WARNING: something' -s 0 -- docker create
  rm -f -- "$FAKE_DIR/docker/create/stderr"
  run lib 'create_args alice a.b "$1" "$2" x64 "$3" "$4" 16; create_container "$5" "$6" "$7" "$8"' \
    "$REPO" "$IMG" "$KEY" "$EXT" "$SETUP" "$REV" "$IMG_ID" "$NET_ID"
  assert_status 1
  assert_output_contains 'docker create: unexpected output'
}

@test "copy_scripts: the container scripts as root-owned files with their modes" {
  fake_reply -- docker cp
  touch "$(fake_dir docker cp)/capture-stdin"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p -- "$TMPDIR"
  run lib 'copy_scripts "$1"' "$CTR_ID"
  assert_status 0
  assert_called docker cp - "$CTR_ID:/"
  local listing
  listing="$(tar -tvf "$FAKE_DIR/stdin.1" | awk '{print $1, $2, $6}')"
  [ "$listing" = "-rwxr-xr-x 0/0 usr/local/bin/fnkc-entrypoint
-rwxr-xr-x 0/0 usr/local/bin/fnkc-projects
-rwxr-xr-x 0/0 usr/local/bin/fnkc-idle-watch
-rw-r--r-- 0/0 usr/local/lib/fnkc/Rprofile.R
-rw-r--r-- 0/0 usr/local/lib/fnkc/environment.R
-rw-r--r-- 0/0 usr/local/lib/fnkc/snapshot.R" ]
  mkdir "$BATS_TEST_TMPDIR/x"
  tar -C "$BATS_TEST_TMPDIR/x" -xf "$FAKE_DIR/stdin.1"
  cmp -- "$REPO_ROOT/container/entrypoint.sh" "$BATS_TEST_TMPDIR/x/usr/local/bin/fnkc-entrypoint"
  cmp -- "$REPO_ROOT/container/snapshot.R" "$BATS_TEST_TMPDIR/x/usr/local/lib/fnkc/snapshot.R"
  [ -z "$(ls -A -- "$TMPDIR")" ]
}

@test "copy_scripts: a failed copy or a missing script surfaces, and the staging directory goes" {
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p -- "$TMPDIR"
  fake_reply -e 'Error: No such container: x' -s 1 -- docker cp
  run lib 'copy_scripts "$1"' "$CTR_ID"
  assert_status 1
  assert_output_contains 'docker cp: Error: No such container'
  [ -z "$(ls -A -- "$TMPDIR")" ]
  mkdir "$BATS_TEST_TMPDIR/c"
  cp -- "$REPO_ROOT/container/entrypoint.sh" "$BATS_TEST_TMPDIR/c/"
  : >"$FAKE_DIR/calls.log"
  FNKC_CONTAINER_DIR="$BATS_TEST_TMPDIR/c" run lib 'copy_scripts "$1"' "$CTR_ID"
  assert_status 1
  assert_output_contains 'container script missing'
  refute_called docker
  [ -z "$(ls -A -- "$TMPDIR")" ]
  run lib 'copy_scripts "$1"' "$CTR_ID:/etc"
  assert_status 1
  refute_called docker
}

@test "container_setup: changes with the arguments, the scripts and the image" {
  mkdir "$BATS_TEST_TMPDIR/c"
  cp -- "$REPO_ROOT"/container/* "$BATS_TEST_TMPDIR/c/"
  export FNKC_CONTAINER_DIR="$BATS_TEST_TMPDIR/c"
  local body='create_args alice a.b "$1" "$2" x64 "$3" "$4" "$5"; container_setup "$6"'
  local a b c d
  a="$(lib "$body" "$REPO" "$IMG" "$KEY" "$EXT" 16 "$IMG_ID")"
  [[ "$a" =~ ^[0-9a-f]{64}$ ]]
  [ "$(lib "$body" "$REPO" "$IMG" "$KEY" "$EXT" 16 "$IMG_ID")" = "$a" ]
  b="$(lib "$body" "$REPO" "$IMG" "$KEY" "$EXT" 1 "$IMG_ID")"
  c="$(lib "$body" "$REPO" "$IMG" "$KEY" "$EXT" 16 "sha256:$NET_ID")"
  echo '# changed' >>"$BATS_TEST_TMPDIR/c/idle-watch.sh"
  d="$(lib "$body" "$REPO" "$IMG" "$KEY" "$EXT" 16 "$IMG_ID")"
  [ "$a" != "$b" ] && [ "$a" != "$c" ] && [ "$a" != "$d" ]
  refute_called docker
}
