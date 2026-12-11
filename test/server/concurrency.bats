#!/usr/bin/env bats
# shellcheck disable=SC2154 # output and status are set by bats' run
# Concurrency (docs/plan.md «Tests to write early»): real gateway requests and admin remove-user running at the same
# time against one stateful fake docker, with the locks taken for real (flock in the configured lockDir).
#
#   two opens            the second start waits for the first and reconnects; one container is created
#   open vs delete       a remove waits for a start and then refuses the running project; a start waits for a
#                        remove and then creates the project afresh
#   open vs offboard     the offboarding check waits for a start and then refuses the running project; a start
#                        that waited for the check finds the key revoked and does not start
#   killed gateway       a request killed with SIGKILL (its whole process group, as a dropped session may be) while
#                        it holds the project and host locks leaves them free; a helper container it left behind is
#                        removed by the next request of that project before its own helper runs
#   image uploads        concurrent installs of one image load it once; a load waits for a pull in progress;
#                        the next upload cleans up after an interrupted one
#
# The fake docker keeps its objects in $FAKE_DIR/obj/<kind>/<name> (one JSON object each) and can hold one call of a
# verb: with $FAKE_DIR/pause.<verb> present, the first such call takes it, writes its process group to
# $FAKE_DIR/paused.<verb> and waits for $FAKE_DIR/go.<verb>.

bats_require_minimum_version 1.5.0

KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyzgwIWV9ejTLZoo+ZZhtojfQhlG/O91bCQiNecT28P alice@laptop'

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway getent
  cp -R -- "$REPO_ROOT/container" "$BATS_TEST_TMPDIR/container"
  LOCKS="$BATS_TEST_TMPDIR/locks"
  STAGING="$BATS_TEST_TMPDIR/staging"
  REPO=ghcr.io/fnkc-stats/r-env
  set_config --arg d "$LOCKS" --arg s "$STAGING" --arg r "$REPO" \
    '.lockDir = $d | .imageStagingDir = $s | .requireProvenance = false | .allowedImages = [$r] | .imageReserve = "1k"
    | .skipExtensions = []'
  NAME=fnkcsh-alice-proj
  IMAGE="$REPO@sha256:$(printf 'd%.0s' {1..64})"
  ID="sha256:$(printf 'a%.0s' {1..64})"
  REV="$(printf '1%.0s' {1..40})"
  PCOMMIT="$(printf '2%.0s' {1..40})"
  PVERSION=2026.07.1-5
  REPOSITORY=ssh://git@git.example.org/team/proj.git
  JOBS=()
  mkdir -p -- "$FAKE_DIR"/obj/{container,volume,network,image}
  image_on_host
  fake_docker
  export LOCKS
}

teardown() {
  local p
  touch -- "$FAKE_DIR"/go.{create,cp,start,run,volume-rm,load,pull}
  for p in "${JOBS[@]}"; do
    kill -9 -- "$p" 2>/dev/null || true
    wait -- "$p" 2>/dev/null || true
  done
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# image_on_host: the pinned environment image, pulled by its digest.
image_on_host() {
  local obj
  obj="$(jq -cn --arg id "$ID" --arg pin "$IMAGE" --arg v "$PVERSION" --arg c "$PCOMMIT" \
    '{Id: $id, RepoDigests: [$pin], RepoTags: [], Architecture: "amd64",
      Config: {Labels: {"positron.version": $v, "positron.commit": $c}}}')"
  printf '%s\n' "$obj" >"$FAKE_DIR/obj/image/${IMAGE//\//_}"
  printf '%s\n' "$obj" >"$FAKE_DIR/obj/image/$ID"
}

fake_docker() {
  mkdir -p -- "$FAKE_DIR/docker"
  cat >"$FAKE_DIR/docker/run" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
o="$FAKE_DIR/obj"
put() { # put <kind> <name> <json>: written whole, so a concurrent reader never sees half an object
  printf '%s\n' "$3" >"$o/$1/.$2.$$" && mv -f -- "$o/$1/.$2.$$" "$o/$1/$2"
}
find_obj() { # find_obj <kind> <name or id>: the object's file
  local f
  [[ "$2" != */* && "$2" != .* ]] || return 1
  [[ ! -f "$o/$1/$2" ]] || { printf '%s\n' "$o/$1/$2"; return 0; }
  for f in "$o/$1"/*; do
    [[ -f "$f" && "$(jq -r '.Id // ""' "$f")" == "$2" ]] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}
inspect() {
  local kind="$1" n f rc=0
  local -a found=()
  shift
  for n in "$@"; do
    if f="$(find_obj "$kind" "$n")"; then found+=("$f"); else
      echo "Error: No such object: $n" >&2
      rc=1
    fi
  done
  if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
  exit "$rc"
}
gate() { # gate <verb>: hold this call while the test wants it held
  local pg
  mv -- "$FAKE_DIR/pause.$1" "$FAKE_DIR/held.$1" 2>/dev/null || return 0
  pg="$(</proc/$$/stat)"
  read -r _ _ _ pg _ <<<"${pg##*) }"
  printf '%s\n' "$pg" >"$FAKE_DIR/paused.$1.new" && mv -- "$FAKE_DIR/paused.$1.new" "$FAKE_DIR/paused.$1"
  for ((i = 0; i < 600; i++)); do
    [[ -e "$FAKE_DIR/go.$1" ]] && return 0
    sleep 0.05
  done
  exit 97
}
newid() { printf '%s %s %s' "$1" "$$" "$(date +%s%N)" | sha256sum | cut -c1-64; }
labels() { # labels <k=v...>: a JSON object
  local l
  for l in "$@"; do jq -cn --arg k "${l%%=*}" --arg v "${l#*=}" '{($k): $v}'; done | jq -cs 'add // {}'
}
running() { # running <file> <true|false>
  put container "${1##*/}" "$(jq -c --argjson r "$2" '.State.Running = $r' "$1")"
}
create() { # create (container or helper) from docker's argv; sets cname, cid
  local -a ls=() env=()
  local image='' rm=0 kind=container
  [[ "$1" == run ]] && kind=helper
  shift
  while (($#)); do
    case "$1" in
      --label) ls+=("$2") && shift ;;
      --name) cname="$2" && shift ;;
      -e | --env) env+=("$2") && shift ;;
      --rm) rm=1 ;;
      --) image="$2" && break ;;
    esac
    shift
  done
  cid="$(newid "$cname")"
  put container "$cname" "$(jq -cn --arg n "/$cname" --arg id "$cid" --arg i "$image" --argjson l "$(labels "${ls[@]}")" \
    --argjson r "$([[ $kind == helper ]] && echo true || echo false)" \
    '{Name: $n, Id: $id, Image: $i, State: {Running: $r}, HostConfig: {Memory: 1073741824},
      Config: {Image: $i, Env: $ARGS.positional, Labels: $l}}' --args "${env[@]}")"
  helper_rm="$rm"
}
case "$1 ${2-}" in
  'info --format') echo 'x86_64 8 33554432000' ;;
  'image inspect') shift 3; inspect image "${@//\//_}" ;;
  'image ls') for f in "$o/image"/sha256:*; do [[ ! -f "$f" ]] || printf '%s\n' "${f##*/}"; done ;;
  'pull -q')
    gate pull
    pin="${4//\//_}"
    put image "$pin" "$(<"$FAKE_DIR/pull-image")"
    put image "$(jq -r .Id "$FAKE_DIR/pull-image")" "$(<"$FAKE_DIR/pull-image")"
    ;;
  'load -q')
    cat >"$FAKE_DIR/load.tar" || exit 1
    gate load
    manifest="$(tar -xOf "$FAKE_DIR/load.tar" manifest.json)" || exit 1
    tag="$(jq -er '.[0].RepoTags[0]' <<<"$manifest")" || exit 1
    config="$(jq -er '.[0].Config' <<<"$manifest")" || exit 1
    image_id="sha256:${config##*/}"
    obj="$(jq -cn --arg id "$image_id" --arg t "$tag" \
      '{Id: $id, RepoTags: [$t], RepoDigests: [], Architecture: "amd64", Size: 100}')"
    put image "${tag//\//_}" "$obj"
    put image "$image_id" "$obj"
    ;;
  'container inspect' | 'volume inspect' | 'network inspect') inspect "$1" "${@:4}" ;;
  'volume create' | 'network create')
    kind="$1" n="${*: -1}"
    shift 2
    ls=()
    while [[ "$1" == --label ]]; do ls+=("$2") && shift 2; done
    put "$kind" "$n" "$(jq -cn --arg n "$n" --arg id "$(newid "$n")" --argjson l "$(labels "${ls[@]}")" '{Name: $n, Id: $id, Labels: $l}')"
    echo "$n"
    ;;
  'volume ls') ls -- "$o/volume" ;;
  'volume rm') gate volume-rm; rm -f -- "$o/volume/$4" ;;
  'network rm') f="$(find_obj network "$4")" && rm -f -- "$f" ;;
  'ps -a') ls -- "$o/container" ;;
  'ps -aq') for f in "$o/container"/*; do [[ ! -f "$f" ]] || jq -r .Id "$f"; done ;;
  'ps -q') for f in "$o/container"/*; do [[ ! -f "$f" ]] || jq -r 'select(.State.Running) | .Id' "$f"; done ;;
  create*) gate create; create "$@"; echo "$cid" ;;
  'cp -') gate cp; cat >/dev/null ;;
  'start --') gate start; f="$(find_obj container "$3")" && running "$f" true && echo "$3" ;;
  'stop --time') f="$(find_obj container "${*: -1}")" && running "$f" false && echo "${*: -1}" ;;
  'exec --')
    if [[ "$4" == cat ]]; then echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyForTests root@proj'; fi
    ;;
  'logs --tail') : ;;
  'diff --') : ;;
  'rm -f' | 'rm --')
    if f="$(find_obj container "${*: -1}")"; then rm -f -- "$f"; else
      echo "Error: No such container: ${*: -1}" >&2
      exit 1
    fi
    ;;
  run*)
    create "$@"
    if [[ " $* " == *" --entrypoint sh "* ]]; then # the checkout reader (checkout.sh): no checkout yet
      ((helper_rm == 0)) || rm -f -- "$o/container/$cname"
      exit 44
    fi
    gate run
    printf '%s\n' @@fnkc:content "$(printf 'f%.0s' {1..64})  -" @@fnkc:branch main @@fnkc:remotes x \
      @@fnkc:unpushed 0 @@fnkc:status
    ((helper_rm == 0)) || rm -f -- "$o/container/$cname"
    ;;
  *)
    echo "fake docker: unexpected call: $*" >&2
    exit 99
    ;;
esac
EOF
  chmod +x -- "$FAKE_DIR/docker/run"
}

# req: a valid StartRequest for project proj.
req() {
  jq -cn --arg p proj --arg r "$REPOSITORY" --arg rev "$REV" --arg i "$IMAGE" --arg v "$PVERSION" --arg c "$PCOMMIT" \
    '{project: $p, repository: $r, revision: $rev, image: $i, positron: {version: $v, commit: $c}, client: "0.9.0"}'
}

# in_bg <tag> <command...>: run in the background, its stdout and stderr in $BATS_TEST_TMPDIR/<tag>.out/.err and its
# status in <tag>.status. fd 3 (bats' own) is closed, so bats never waits for a held job.
in_bg() {
  local tag="$1"
  shift
  {
    local rc=0
    "$@" >"$BATS_TEST_TMPDIR/$tag.out" 2>"$BATS_TEST_TMPDIR/$tag.err" || rc=$?
    printf '%s\n' "$rc" >"$BATS_TEST_TMPDIR/$tag.status.new"
    mv -- "$BATS_TEST_TMPDIR/$tag.status.new" "$BATS_TEST_TMPDIR/$tag.status"
  } 3>&- &
  JOBS+=("$!")
}

# finished <tag>: wait for in_bg's job; then $status and $output are its own, as after bats' run.
finished() {
  wait_for "$BATS_TEST_TMPDIR/$1.status"
  status="$(<"$BATS_TEST_TMPDIR/$1.status")"
  output="$(<"$BATS_TEST_TMPDIR/$1.out")"
  stderr="$(<"$BATS_TEST_TMPDIR/$1.err")"
}

start_req() { gateway 'agent start' <<<"$(req)"; }

# in_session <ssh command> [serve option...]: gateway, in a session (and process group) of its own, so that a test
# can kill the whole request as a dropped connection or an operator may.
in_session() {
  local cmd="$1"
  shift
  setsid env -i SSH_ORIGINAL_COMMAND="$cmd" SSH_CONNECTION='203.0.113.5 50022 198.51.100.7 22' \
    "$GW/fnkc-ctl" serve --user alice --agent-config "$GW_CONFIG" --path "$GW_PATH" "$@"
}

admin() {
  local sub="$1"
  shift
  bash "$REPO_ROOT/server/admin/$sub.sh" --account fnkcsh --agent-config "$GW_CONFIG" "$@"
}

# admin_setup: the gateway account's home for the admin commands, and alice enrolled with add-user.
admin_setup() {
  HOME_DIR="$BATS_TEST_TMPDIR/home"
  mkdir -p -- "$HOME_DIR"
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$HOME_DIR:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  rm -f -- "$GW_KEYS/alice.pub"
  admin add-user alice "$KEY"
  [[ -f "$GW_KEYS/alice.pub" ]]
}

# wait_for <file> [text]: wait until the file exists and, if given, contains the text.
wait_for() {
  local i
  for ((i = 0; i < 400; i++)); do
    [[ -e "$1" ]] && { [[ $# == 1 ]] || grep -qF -- "$2" "$1"; } && return 0
    sleep 0.05
  done
  printf 'timed out waiting for %s\ncalls:\n' "$1" >&2
  cat -- "$FAKE_DIR/calls.log" >&2
  return 1
}

# hold <verb>: the next docker call of the verb waits until go <verb>.
hold() { : >"$FAKE_DIR/pause.$1"; }
go() { : >"$FAKE_DIR/go.$1"; }

lock_free() { flock -n "$LOCKS/$1.kernel" true; }
wait_for_lock() { flock -w 5 "$LOCKS/$1.kernel" true; }

# still_waiting <n>: for a second, no docker call is made beyond the first <n>.
still_waiting() {
  sleep 1
  local now
  now="$(calls_now)"
  ((now == $1)) || {
    printf 'expected no docker calls after the first %s:\n' "$1" >&2
    grep -E '^docker ' "$FAKE_DIR/calls.log" | tail -n +"$(($1 + 1))" >&2
    return 1
  }
}

calls_now() { grep -cE '^docker ' "$FAKE_DIR/calls.log" || true; }

# in_session_start: a start in a session of its own (a background job's stdin would be /dev/null).
in_session_start() { in_session 'agent start' <<<"$(req)"; }

# upload_fixture: a second pin with the client's real upload stream, distinct from the start's image.
upload_fixture() {
  local fixture="$BATS_TEST_DIRNAME/../fixtures/upload" index_sum config_sum
  index_sum="$(sha256sum -- "$fixture/index.json")"
  config_sum="$(sha256sum -- "$fixture/config.json")"
  UPLOAD_PIN="$REPO@sha256:${index_sum%% *}"
  UPLOAD_RECORD="$STAGING/loaded/${index_sum%% *}"
  UPLOAD_ID="sha256:${config_sum%% *}"
  UPLOAD_STREAM="$fixture/upload.stream"
}

in_session_upload() { in_session "agent install-image $UPLOAD_PIN" < <(cat -- "$UPLOAD_STREAM"); }

# Mark the blocking image-store flock call while preserving the kernel lock and its real timeout.
watch_image_store_wait() {
  local wrapper="${GW_PATH%%:*}/flock"
  {
    printf '#!/usr/bin/env bash\nwait_file=%q\n' "$BATS_TEST_TMPDIR/waiting-image-store"
    cat <<'EOF'
if [[ "$1" == -E && "$(readlink -- "/proc/$$/fd/${*: -1}")" == */image-store.kernel ]]; then
  : >"$wait_file"
fi
exec /usr/bin/flock "$@"
EOF
  } >"$wrapper"
  chmod +x -- "$wrapper"
}

# wait_for_call <regex>: until a docker call matching it is in the log.
wait_for_call() {
  local i
  for ((i = 0; i < 400; i++)); do
    grep -qE "^docker $1" "$FAKE_DIR/calls.log" && return 0
    sleep 0.05
  done
  printf 'timed out waiting for docker %s\n' "$1" >&2
  return 1
}

# helpers: the read helper containers of proj among the fake's objects, one per line.
helpers() {
  local f
  for f in "$FAKE_DIR/obj/container"/fnkcsh.read.alice.proj.*; do [[ ! -f "$f" ]] || printf '%s\n' "${f##*/}"; done
}
count() { grep -cE "^docker $1( |\$)" "$FAKE_DIR/calls.log" || true; }
# line_of <regex>: the line number of the first (or with -l the last) docker call matching.
line_of() {
  if [[ "$1" == -l ]]; then grep -nE "^docker $2" "$FAKE_DIR/calls.log" | tail -n 1 | cut -d: -f1; else
    grep -nE "^docker $1" "$FAKE_DIR/calls.log" | head -n 1 | cut -d: -f1
  fi
}

# stopped_project: proj exists with its container stopped (created by a start, then stopped).
stopped_project() {
  run --separate-stderr gateway 'agent start' <<<"$(req)"
  assert_status 0
  jq -c '.State.Running = false' "$FAKE_DIR/obj/container/$NAME" >"$BATS_TEST_TMPDIR/c" &&
    mv -- "$BATS_TEST_TMPDIR/c" "$FAKE_DIR/obj/container/$NAME"
  : >"$FAKE_DIR/calls.log"
}

# kill_held <verb>: SIGKILL every process in the session of the request whose docker call is held (in_session). Not
# only its process group: timeout(1) puts docker in a group of its own.
kill_held() {
  local sid mine
  sid="$(<"$FAKE_DIR/paused.$1")"
  mine="$(</proc/$BASHPID/stat)"
  read -r _ _ _ mine _ <<<"${mine##*) }"
  [[ "$sid" =~ ^[0-9]+$ && "$sid" != "$mine" ]] || {
    echo "the held call is in this test's own session" >&2
    return 1
  }
  # All at once, never one by one: a request that outlived its docker call by a moment would run its on_exit handlers.
  # Stopped first, so that nothing forks or cleans up between the scan and the kill.
  local -a pids
  session_pids "$sid"
  ((${#pids[@]})) || return 1
  kill -STOP -- "${pids[@]}" 2>/dev/null || true
  session_pids "$sid"
  kill -9 -- "${pids[@]}" 2>/dev/null || true
}

# session_pids <sid>: the processes of the session, into the caller's pids (builtins only: no fork while scanning).
session_pids() {
  local f st
  pids=()
  for f in /proc/[0-9]*/stat; do
    read -r st 2>/dev/null <"$f" || continue
    read -r _ _ _ st _ <<<"${st##*) }"
    if [[ "$st" == "$1" ]]; then
      f="${f#/proc/}"
      pids+=("${f%/stat}")
    fi
  done
}

# --- two opens ------------------------------------------------------------------------------------------------

@test "concurrency: two opens of one project: the second waits for the first, then reconnects; one container" {
  hold create
  in_bg a start_req
  wait_for "$FAKE_DIR/paused.create"
  in_bg b start_req
  local n
  n="$(calls_now)"
  still_waiting "$n"
  refute lock_free project-alice-proj
  go create
  finished a
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  finished b
  assert_status 0
  [[ "$(reply_field .result.created)" == false && "$(reply_field .result.container)" == "\"$NAME\"" ]]
  [[ "$(count create)" == 1 && "$(count start)" == 1 ]]
  lock_free project-alice-proj
  lock_free host
}

# --- open vs checkout -----------------------------------------------------------------------------------------

@test "concurrency: a checkout during a start reads nothing until the start lets go, then reports its container" {
  hold create
  in_bg a start_req
  wait_for "$FAKE_DIR/paused.create"
  in_bg chk gateway 'agent checkout proj'
  # Not even the container is read before the project lock: a stale read would miss the container being created.
  still_waiting "$(calls_now)"
  go create
  finished a
  assert_status 0
  finished chk
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg r "$REPOSITORY" '{container: {repository: $r, running: true}, checkout: "none"}')" ]]
  lock_free project-alice-proj
}

# --- open vs delete -------------------------------------------------------------------------------------------

@test "concurrency: open vs delete: a remove waits for the start, then refuses the running project; nothing goes" {
  stopped_project
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 0
  local fp
  fp="$(jq -r .result.fingerprint <<<"$output")"
  : >"$FAKE_DIR/calls.log"
  hold cp
  in_bg open start_req
  wait_for "$FAKE_DIR/paused.cp"
  in_bg del gateway "agent remove proj $fp"
  still_waiting "$(calls_now)"
  go cp
  finished open
  assert_status 0
  finished del
  assert_status 1
  [[ "$(reply_field .error)" == '"proj is running: stop it first"' ]]
  refute grep -qE '^docker (rm|volume rm|network rm) ' "$FAKE_DIR/calls.log"
  [[ -f "$FAKE_DIR/obj/container/$NAME" && -f "$FAKE_DIR/obj/volume/$NAME-project" ]]
  lock_free project-alice-proj
}

@test "concurrency: open vs delete: a start waits for the removal, then creates the project afresh" {
  stopped_project
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 0
  local fp
  fp="$(jq -r .result.fingerprint <<<"$output")"
  : >"$FAKE_DIR/calls.log"
  hold volume-rm
  in_bg del gateway "agent remove proj $fp"
  wait_for "$FAKE_DIR/paused.volume-rm"
  in_bg open start_req
  still_waiting "$(calls_now)"
  go volume-rm
  finished del
  assert_status 0
  [[ "$(reply_field '.result.removed | first, last')" == "$(printf '"%s"\n"%s-net"' "$NAME" "$NAME")" ]]
  finished open
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  # The start created the volumes again only after the removal's last deletion.
  (($(line_of -l 'network rm') < $(line_of 'volume create')))
  [[ -f "$FAKE_DIR/obj/volume/$NAME-project" && -f "$FAKE_DIR/obj/network/$NAME-net" ]]
  lock_free project-alice-proj
}

# --- open vs offboard -----------------------------------------------------------------------------------------

@test "concurrency: open vs offboard: the check waits for the start, then refuses the running project; key kept" {
  admin_setup
  stopped_project
  hold cp
  in_bg open start_req
  wait_for "$FAKE_DIR/paused.cp"
  in_bg off admin remove-user alice
  # The listing needs no lock; the inspection waits for the project lock.
  wait_for_call 'volume ls'
  still_waiting "$(calls_now)"
  # No removal helper yet (the start's own checkout reader runs sh, the removal helper bash).
  refute grep -qE '^docker run .* --entrypoint bash ' "$FAKE_DIR/calls.log"
  go cp
  finished open
  assert_status 0
  finished off
  ((status != 0))
  [[ "$output" == *'proj: not checked: proj is running: stop it first'* ]]
  [[ -f "$GW_KEYS/alice.pub" ]] && grep -q 'fnkc-ctl-sh:alice$' "$HOME_DIR/.ssh/authorized_keys"
  refute grep -qE '^docker stop ' "$FAKE_DIR/calls.log"
}

@test "concurrency: open vs offboard: a start that waited for the check finds the key revoked and does not start" {
  admin_setup
  stopped_project
  hold run
  in_bg off admin remove-user alice
  wait_for "$FAKE_DIR/paused.run"
  in_bg open start_req
  still_waiting "$(calls_now)"
  go run
  finished off
  assert_status 0
  [[ "$output" == *'alice revoked'* ]]
  finished open
  assert_status 1
  [[ "$(reply_field .error)" == "\"no SSH key for user 'alice' on this host\"" ]]
  refute grep -qE '^docker start ' "$FAKE_DIR/calls.log"
  [[ "$(jq -r .State.Running "$FAKE_DIR/obj/container/$NAME")" == false ]]
  lock_free project-alice-proj
  lock_free host
}

# --- killed gateway -------------------------------------------------------------------------------------------

@test "concurrency: a start killed while it holds the project and host locks leaves both free; the next start works" {
  hold start
  in_bg killed in_session_start
  wait_for "$FAKE_DIR/paused.start"
  refute lock_free project-alice-proj
  refute lock_free host
  kill_held start
  finished killed
  wait_for_lock project-alice-proj
  wait_for_lock host
  run --separate-stderr gateway 'agent start' <<<"$(req)"
  assert_status 0
  # The container the killed start created is the one started now: same setup, nothing created twice.
  [[ "$(reply_field .result.created)" == false && "$(count create)" == 1 ]] || {
    printf 'reply: %s\nstderr: %s\ncalls:\n' "$output" "$stderr" >&2
    cat -- "$FAKE_DIR/calls.log" >&2
    return 1
  }
}

@test "concurrency: a remove-check killed while its helper runs: the lock is free and the next one removes the helper" {
  stopped_project
  hold run
  in_bg killed in_session 'agent remove-check proj'
  wait_for "$FAKE_DIR/paused.run"
  local helper
  helper="$(helpers)"
  [[ "$helper" =~ ^fnkcsh\.read\.alice\.proj\.[0-9a-f]{12}$ ]]
  refute lock_free project-alice-proj
  kill_held run
  finished killed
  wait_for_lock project-alice-proj
  # The killed docker CLI left its helper container behind.
  [[ -f "$FAKE_DIR/obj/container/$helper" ]]
  : >"$FAKE_DIR/calls.log"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 0
  assert_called docker rm -f -- "$helper"
  (($(line_of "rm -f -- $helper") < $(line_of 'run ')))
  [[ -z "$(helpers)" ]]
}

# --- image uploads --------------------------------------------------------------------------------------------

@test "concurrency: two uploads of the same image wait and load it once" {
  upload_fixture
  hold load
  in_bg first in_session_upload
  wait_for "$FAKE_DIR/paused.load"
  refute lock_free image-upload

  in_bg second in_session_upload
  wait_for "$BATS_TEST_TMPDIR/second.err" 'Waiting for another image upload to this host to finish'
  [[ ! -e "$BATS_TEST_TMPDIR/second.status" ]]
  go load

  finished first
  assert_status 0
  [[ "$(reply_field .result.installed)" == true ]]
  finished second
  assert_status 0
  [[ "$(reply_field .result.installed)" == true ]]
  [[ "$(count load)" == 1 && "$(<"$UPLOAD_RECORD")" == "$UPLOAD_ID" ]]
  refute compgen -G "$STAGING/upload-*"
}

@test "concurrency: an upload waits for a start pulling another image under the image-store lock" {
  upload_fixture
  set_config '.pullImages = true'
  mv -- "$FAKE_DIR/obj/image/${IMAGE//\//_}" "$FAKE_DIR/pull-image"
  rm -- "$FAKE_DIR/obj/image/$ID"
  watch_image_store_wait
  hold pull
  in_bg opening in_session_start
  wait_for "$FAKE_DIR/paused.pull"
  refute lock_free image-store

  in_bg uploading in_session_upload
  wait_for "$BATS_TEST_TMPDIR/waiting-image-store"
  refute lock_free image-upload
  [[ "$(count load)" == 0 ]]
  go pull

  finished opening
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  finished uploading
  assert_status 0
  [[ "$(reply_field .result.installed)" == true ]]
  [[ "$(count pull)" == 1 && "$(count load)" == 1 && "$(<"$UPLOAD_RECORD")" == "$UPLOAD_ID" ]]
  wait_for_lock image-store
}

@test "concurrency: killing an upload releases both image locks and the next upload removes its staging directory" {
  upload_fixture
  hold load
  in_bg killed in_session_upload
  wait_for "$FAKE_DIR/paused.load"
  refute lock_free image-upload
  refute lock_free image-store
  kill_held load
  finished killed
  assert_status 137
  wait_for_lock image-upload
  wait_for_lock image-store
  compgen -G "$STAGING/upload-*"
  [[ ! -e "$UPLOAD_RECORD" ]]

  run --separate-stderr in_session_upload
  assert_status 0
  [[ "$(reply_field .result.installed)" == true ]]
  [[ "$(count load)" == 2 && "$(<"$UPLOAD_RECORD")" == "$UPLOAD_ID" ]]
  refute compgen -G "$STAGING/upload-*"
}
