#!/usr/bin/env bats
# shellcheck disable=SC2154 # output and stderr are set by bats' run
# `admin remove-project` and `admin stop-all` (server/admin/{remove-project,stop-all}.sh, server/lib/stop.sh) with a
# fake docker: the report, deletion only when all work is on Gitea (or --lose-work), refusals and docker failures
# surface, stops under the project lock, one failed stop does not stop the others, confirmation, hostile names.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  setup_fakes getent logger
  export FNKC_LOG=stderr
  HOME_DIR="$BATS_TEST_TMPDIR/home"
  LOCKS="$BATS_TEST_TMPDIR/locks"
  CONF="$BATS_TEST_TMPDIR/agent.json"
  mkdir -p -- "$HOME_DIR" "$FAKE_DIR"/obj/{container,volume,network}
  jq -n --arg k "$BATS_TEST_TMPDIR/keys" --arg l "$LOCKS" --arg s "$BATS_TEST_TMPDIR/staging" \
    '{keysDir: $k, lockDir: $l, imageStagingDir: $s, allowedImages: ["ghcr.io/fnkc-stats/r-env"],
      requireProvenance: false}' >"$CONF"
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$HOME_DIR:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  local d
  d="$(fake_dir logger)"
  printf '#!/bin/bash\nprintf "%%s %%s %%s\\n" "$2" "$4" "$6" >>"$FAKE_DIR/journal"\n' >"$d/run"
  chmod +x -- "$d/run"
  : >"$FAKE_DIR/journal"
  export HOME_DIR LOCKS CONF
  fake_docker
}

admin() {
  local sub="$1"
  shift
  bash "$REPO_ROOT/server/admin/$sub.sh" --account fnkcsh --agent-config "$CONF" "$@"
}

# The fake docker: objects in $FAKE_DIR/obj/<kind>/<name>. `ps -aq` lists every container, `ps -q` the running ones
# (filters ignored: the scripts check ownership themselves). The read helper answers $FAKE_DIR/helper.<project> (else
# a clean checkout). `stop`, `rm`, `volume rm` and `network rm` record whether the project's lock was held
# ($FAKE_DIR/locks.log) and change the objects; $FAKE_DIR/fail.<name> makes the call on that object fail, and
# $FAKE_DIR/fail.docker makes every call fail.
fake_docker() {
  mkdir -p -- "$FAKE_DIR/docker"
  cat >"$FAKE_DIR/docker/run" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
o="$FAKE_DIR/obj"
inspect() {
  local kind="$1" n f rc=0
  local -a found=()
  shift
  for n in "$@"; do
    f="$(grep -lx -- "$n" "$o/$kind"/*.id 2>/dev/null | head -n 1)"
    f="${f%.id}"
    [[ -n "$f" ]] || f="$o/$kind/$n"
    if [[ -f "$f" ]]; then found+=("$f"); else
      echo "Error: No such object: $n" >&2
      rc=1
    fi
  done
  if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
  exit "$rc"
}
# locked <name>: was the lock of the project behind fnkcsh-<user>-<project>[-...] held at this call?
locked() {
  local n="${1#fnkcsh-}" u p
  u="${n%%-*}" p="${n#*-}"
  for l in "$LOCKS"/project-"$u"-*.kernel; do
    [[ -e "$l" ]] || continue
    p="${l##*/project-"$u"-}"
    p="${p%.kernel}"
    [[ "$n" == "$u-$p" || "$n" == "$u-$p-"* ]] || continue
    if flock -n "$l" true; then echo "$2 $1 unlocked"; else echo "$2 $1 locked"; fi >>"$FAKE_DIR/locks.log"
    return
  done
  echo "$2 $1 nolock" >>"$FAKE_DIR/locks.log"
}
fail_on() {
  [[ ! -e "$FAKE_DIR/fail.$1" ]] || { cat -- "$FAKE_DIR/fail.$1" >&2; exit 1; }
}
gone() { # gone <kind> <name or id>
  local f
  f="$(grep -lx -- "$2" "$o/$1"/*.id 2>/dev/null | head -n 1)"
  f="${f%.id}"
  [[ -n "$f" ]] || f="$o/$1/$2"
  [[ -f "$f" ]] || { echo "Error: No such $1: $2" >&2; exit 1; }
  locked "${f##*/}" "$3"
  fail_on "${f##*/}"
  rm -f -- "$f" "$f.id"
}
helper() {
  local a p=''
  for a in "$@"; do
    [[ "$a" != fnkcsh-*-project:/work:ro ]] || { p="${a#fnkcsh-*-}"; p="${p%-project:/work:ro}"; }
  done
  if [[ -e "$FAKE_DIR/helper.$p" ]]; then cat -- "$FAKE_DIR/helper.$p"; else
    printf '%s\n' @@fnkc:content "$(printf 'f%.0s' {1..64})  -" @@fnkc:branch main @@fnkc:remotes x \
      @@fnkc:unpushed 0 @@fnkc:status
  fi
}
[[ ! -e "$FAKE_DIR/fail.docker" ]] || { echo 'Cannot connect to the Docker daemon' >&2; exit 1; }
case "$1 ${2-}" in
  'ps -aq') for f in "$o"/container/*; do [[ "$f" == *.id || ! -e "$f" ]] || basename -- "$f"; done; exit 0 ;;
  'ps -q') for f in "$o"/container/*; do
      [[ "$f" == *.id || ! -e "$f" ]] || ! jq -e '.State.Running' "$f" >/dev/null || basename -- "$f"
    done; exit 0 ;;
  'ps -a')
    if [[ "${3-}" == --no-trunc ]]; then
      for f in "$o"/container/*; do
        [[ "$f" == *.id || ! -e "$f" ]] ||
          jq -r 'select(.Config.Labels["fnkcsh.helper"] != null) | "\(.Id) \(.Name | ltrimstr("/"))"' "$f"
      done
    fi
    exit 0 ;;
  'volume ls') ls -- "$o/volume"; exit 0 ;;
  'container inspect' | 'volume inspect' | 'network inspect') inspect "$1" "${@:4}" ;;
  'diff --') exit 0 ;;
  'rm -f')
    [[ ! "$4" =~ ^[0-9a-f]{64}$ ]] || gone container "$4" rm
    exit 0 ;;
  'stop --time')
    n="${*: -1}"
    locked "$n" stop
    fail_on "$n"
    jq -c '.State.Running = false' "$o/container/$n" >"$o/container/$n.new" && mv -- "$o/container/$n.new" "$o/container/$n"
    exit 0 ;;
  'rm --') gone container "$3" rm; exit 0 ;;
  'volume rm') gone volume "$4" rm; exit 0 ;;
  'network rm') gone network "$4" rm; exit 0 ;;
  run*) helper "$@"; exit ;;
esac
echo "fake docker: unexpected call: $*" >&2
exit 99
EOF
  chmod +x -- "$FAKE_DIR/docker/run"
}

labels() { jq -cn --arg u "$1" --arg p "$2" '{"fnkcsh.managed": "1", "fnkcsh.user": $u, "fnkcsh.project": $p}'; }

# project <user> <name> [running]: a container (started 2026-11-30 10:00), its project volume and network.
project() {
  local id nid
  id="$(printf '%s' "$1-$2" | sha256sum)"
  nid="$(printf 'net-%s' "$1-$2" | sha256sum)"
  jq -cn --arg n "/fnkcsh-$1-$2" --arg id "${id%% *}" --argjson r "${3:-false}" \
    --arg img "sha256:$(printf 'a%.0s' {1..64})" --argjson l "$(labels "$1" "$2")" '
    {Id: $id, Name: $n, Image: $img, State: {Running: $r, StartedAt: "2026-11-30T10:00:05.123Z"}, Config: {Labels: $l}}' \
    >"$FAKE_DIR/obj/container/fnkcsh-$1-$2"
  printf '%s\n' "${id%% *}" >"$FAKE_DIR/obj/container/fnkcsh-$1-$2.id"
  jq -cn --arg n "fnkcsh-$1-$2-project" --argjson l "$(labels "$1" "$2")" '{Name: $n, Labels: $l}' \
    >"$FAKE_DIR/obj/volume/fnkcsh-$1-$2-project"
  jq -cn --arg n "fnkcsh-$1-$2-net" --arg id "${nid%% *}" --argjson l "$(labels "$1" "$2")" \
    '{Id: $id, Name: $n, Labels: $l}' >"$FAKE_DIR/obj/network/fnkcsh-$1-$2-net"
  printf '%s\n' "${nid%% *}" >"$FAKE_DIR/obj/network/fnkcsh-$1-$2-net.id"
}
unpushed() { # unpushed <project>: two commits not on Gitea and a changed file
  printf '%s\n' @@fnkc:content "$(printf 'f%.0s' {1..64})  -" @@fnkc:branch main @@fnkc:remotes x @@fnkc:unpushed 2 \
    'abc1234 one' 'def5678 two' @@fnkc:status ' M R/a.R' '?? new file.csv' >"$FAKE_DIR/helper.$1"
}
no_removal() { refute grep -qE '^docker (rm|volume rm|network rm) ' "$FAKE_DIR/calls.log"; }

# --- remove-project --------------------------------------------------------------------------------------------------

@test "remove-project: the report of a project with all work on Gitea; nothing deleted, no journal line" {
  project alice a
  run --separate-stderr admin remove-project alice a
  assert_status 0
  [[ "$(head -n 1 <<<"$output")" == "# Delete a on $(uname -n)?" ]]
  assert_output_contains '**No work that is not on Gitea was found.** The checkout in ~/a (branch main) has nothing'
  [[ "$output" == *" Outside the project folder, the container"$'’'"s home holds only files"* ]]
  assert_output_contains '- container fnkcsh-alice-a'
  assert_output_contains '- volume fnkcsh-alice-a-project: the project folder ~/a: the git checkout, data and results'
  assert_output_contains '- network fnkcsh-alice-a-net'
  no_removal
  [ ! -s "$FAKE_DIR/journal" ]
}

@test "remove-project: work not on Gitea is listed; --delete refuses it and deletes nothing" {
  project alice a
  unpushed a
  run --separate-stderr admin remove-project alice a
  assert_status 0
  assert_output_contains '- 2 commits not pushed to Gitea'
  assert_output_contains '- `abc1234 one`'
  assert_output_contains '- `~/a/R/a.R  (modified)`'
  assert_output_contains '- `~/a/new file.csv`'
  run --separate-stderr admin remove-project alice a --delete
  assert_status 1
  [[ "$stderr" == *'not deleted: the work above is not on Gitea. Ask alice to push it'*'or add --lose-work'* ]]
  no_removal
  [ -f "$FAKE_DIR/obj/volume/fnkcsh-alice-a-project" ]
  grep -q 'user=alice command=admin-remove-project .*project=a lostWork=true .*result=error error="not deleted: work not on Gitea"' \
    "$FAKE_DIR/journal"
}

@test "remove-project: --delete --lose-work deletes container, volumes and network by ID, under the project lock" {
  project alice a
  project alice b
  unpushed a
  run --separate-stderr admin remove-project alice a --delete --lose-work
  assert_status 0
  [[ "$output" == *"Deleted alice's a: fnkcsh-alice-a, fnkcsh-alice-a-project, fnkcsh-alice-a-net" ]]
  assert_called docker rm -- "$(printf '%s' alice-a | sha256sum | cut -d' ' -f1)"
  assert_called docker volume rm -- fnkcsh-alice-a-project
  assert_called docker network rm -- "$(printf 'net-%s' alice-a | sha256sum | cut -d' ' -f1)"
  refute grep -qE '^docker (rm|volume rm|network rm) .*(-f|--force)' "$FAKE_DIR/calls.log"
  [ "$(grep -c ' unlocked\| nolock' "$FAKE_DIR/locks.log")" = 0 ]
  [ "$(grep -c ' locked' "$FAKE_DIR/locks.log")" = 3 ]
  [ ! -e "$FAKE_DIR/obj/container/fnkcsh-alice-a" ] && [ ! -e "$FAKE_DIR/obj/volume/fnkcsh-alice-a-project" ]
  [ -e "$FAKE_DIR/obj/container/fnkcsh-alice-b" ]
  grep -q 'user=alice command=admin-remove-project .*project=a lostWork=true removed=fnkcsh-alice-a,fnkcsh-alice-a-project,fnkcsh-alice-a-net .*result=ok' \
    "$FAKE_DIR/journal"
}

@test "remove-project: --delete of a clean project of a revoked user deletes it" {
  project bob p
  run --separate-stderr admin remove-project bob p --delete
  assert_status 0
  [[ "$output" == *"Deleted bob's p: "* ]]
  grep -q 'user=bob command=admin-remove-project .*lostWork=false .*result=ok' "$FAKE_DIR/journal"
}

@test "remove-project: a running project, a recovery container or a foreign object refuses, nothing deleted" {
  project alice a true
  run --separate-stderr admin remove-project alice a --delete --lose-work
  assert_status 1
  [[ "$stderr" == *'a is running: stop it first'* ]]
  no_removal
  grep -q 'command=admin-remove-project .*result=error' "$FAKE_DIR/journal"
  project alice b
  jq -cn '{Name: "/fnkcsh.recovery.alice.b", Config: {Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice",
    "fnkcsh.project": "b"}}, State: {Running: false}}' >"$FAKE_DIR/obj/container/fnkcsh.recovery.alice.b"
  run --separate-stderr admin remove-project alice b
  assert_status 1
  [[ "$stderr" == *'a recovery container fnkcsh.recovery.alice.b exists'* ]]
  # Under alice's names but bob's labels.
  project alice c
  jq -c '.Labels."fnkcsh.user" = "bob"' "$FAKE_DIR/obj/volume/fnkcsh-alice-c-project" >"$FAKE_DIR/v"
  mv -- "$FAKE_DIR/v" "$FAKE_DIR/obj/volume/fnkcsh-alice-c-project"
  run --separate-stderr admin remove-project alice c --delete --lose-work
  assert_status 1
  [[ "$stderr" == *'refusing volume not owned by this user/project: fnkcsh-alice-c-project'* ]]
  no_removal
}

@test "remove-project: docker failures surface: a failing volume rm stops the deletion with docker's error" {
  project alice a
  echo 'Error response from daemon: volume is in use' >"$FAKE_DIR/fail.fnkcsh-alice-a-project"
  local warning='Deleting a stopped at fnkcsh-alice-a-project; deleted before: fnkcsh-alice-a'
  FNKC_LOG=journal run --separate-stderr admin remove-project alice a --delete
  assert_status 1
  [[ "$stderr" == *'cannot delete fnkcsh-alice-a-project: Error response from daemon: volume is in use'* ]]
  [[ "$stderr" == *"$warning"* ]]
  grep -Fq -- "user.warning $warning" "$FAKE_DIR/journal"
  refute grep -q '^docker network rm' "$FAKE_DIR/calls.log"
  grep -q 'command=admin-remove-project .*result=error' "$FAKE_DIR/journal"
  : >"$FAKE_DIR/fail.docker"
  run --separate-stderr admin remove-project alice a
  assert_status 1
  [[ "$stderr" == *'Cannot connect to the Docker daemon'* ]]
}

@test "remove-project: hostile names: invalid user or project refused; control characters in file names shown as ?" {
  run --separate-stderr admin remove-project alice '../x'
  assert_status 1
  run --separate-stderr admin remove-project 'al-ice' a
  assert_status 1
  run --separate-stderr admin remove-project alice a b
  assert_status 1
  [[ "$stderr" == *'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project'* ]]
  [ ! -s "$FAKE_DIR/calls.log" ] || refute grep -q '^docker' "$FAKE_DIR/calls.log"
  project alice a
  printf '%s\n' @@fnkc:content "$(printf 'f%.0s' {1..64})  -" @@fnkc:branch main @@fnkc:remotes x @@fnkc:unpushed 0 \
    @@fnkc:status $'?? evil\e[2Jname' >"$FAKE_DIR/helper.a"
  run --separate-stderr admin remove-project alice a
  assert_status 0
  assert_output_contains '- `~/a/evil?[2Jname`'
  [[ "$output" != *$'\e'* ]]
}

# --- stop-all --------------------------------------------------------------------------------------------------------

@test "stop-all: lists and stops the user's running projects under their project locks, not others'" {
  project alice a true
  project alice b true
  project alice c
  project bob a true
  # A recovery container that runs is not a project container; a container under alice's name with bob's labels is
  # not hers.
  jq -cn --argjson l "$(labels alice a)" '{Name: "/fnkcsh.recovery.alice.a", Config: {Labels: $l}, State: {Running: true}}' \
    >"$FAKE_DIR/obj/container/fnkcsh.recovery.alice.a"
  jq -cn --argjson l "$(labels bob d)" '{Name: "/fnkcsh-alice-d", Config: {Labels: $l}, State: {Running: true}}' \
    >"$FAKE_DIR/obj/container/fnkcsh-alice-d"
  SUDO_USER=admin1 run --separate-stderr admin stop-all alice --yes
  assert_status 0
  [ "$output" = $'  alice: a (since 2026-11-30 10:00)\n  alice: b (since 2026-11-30 10:00)\nalice: stopped a, b' ]
  [ "$(cat "$FAKE_DIR/locks.log")" = $'stop fnkcsh-alice-a locked\nstop fnkcsh-alice-b locked' ]
  refute grep -q 'stop .*fnkcsh-bob-a\|stop .*recovery\|stop .*alice-d' "$FAKE_DIR/calls.log"
  grep -q 'user=alice command=admin-stop-all by=admin1 stopped=alice/a,alice/b .*result=ok' "$FAKE_DIR/journal"
}

@test "stop-all: --all-users stops every user's projects; the journal names them" {
  project alice a true
  project bob x true
  project bob y
  run --separate-stderr admin stop-all --all-users --yes
  assert_status 0
  [ "$output" = $'  alice: a (since 2026-11-30 10:00)\n  bob: x (since 2026-11-30 10:00)\nalice: stopped a\nbob: stopped x' ]
  grep -q 'user=\* command=admin-stop-all .*stopped=alice/a,bob/x .*result=ok' "$FAKE_DIR/journal"
}

test_helper() {
  local name="$1" id user="$2" project="$3" kind="$4"
  id="$(printf '%s' "$name" | sha256sum)"
  id="${id%% *}"
  jq -cn --arg id "$id" --arg name "/$name" --arg u "$user" --arg p "$project" --arg k "$kind" '
    {Id: $id, Name: $name, Config: {Labels: {"fnkcsh.helper": $k, "fnkcsh.helper.user": $u, "fnkcsh.helper.project": $p}}}
  ' >"$FAKE_DIR/obj/container/$name"
  printf '%s\n' "$id" >"$FAKE_DIR/obj/container/$name.id"
}

@test "stop-all: host-wide sweep removes only labelled helpers of unlocked projects, even without running projects" {
  local orphan=fnkcsh.read.alice.a.b.0123456789ab active=fnkcsh.ext.bob.a.b.0123456789ab
  local wrong=fnkcsh.read.alice.other.0123456789ab unrelated=unrelated fd id
  test_helper "$orphan" alice a.b read
  test_helper "$active" bob a.b ext
  test_helper "$wrong" bob other read
  test_helper "$unrelated" alice a.b read
  id="$(<"$FAKE_DIR/obj/container/$orphan.id")"
  mkdir -m 700 -- "$LOCKS"
  exec {fd}>"$LOCKS/project-bob-a.b.kernel"
  flock -n "$fd"

  run --separate-stderr admin stop-all alice --yes
  assert_status 0
  [ -f "$FAKE_DIR/obj/container/$orphan" ]

  run --separate-stderr admin stop-all --all-users --yes
  assert_status 0
  [ "$output" = 'no project is running' ]
  exec {fd}>&-
  assert_called docker rm -f -- "$id"
  [ ! -e "$FAKE_DIR/obj/container/$orphan" ]
  [ -f "$FAKE_DIR/obj/container/$active" ]
  [ -f "$FAKE_DIR/obj/container/$wrong" ]
  [ -f "$FAKE_DIR/obj/container/$unrelated" ]
}

@test "stop-all: asks first; without a terminal and without --yes it refuses and stops nothing" {
  project alice a true
  local orphan=fnkcsh.read.alice.other.0123456789ab
  test_helper "$orphan" alice other read
  run --separate-stderr admin stop-all --all-users </dev/null
  assert_status 1
  [[ "$stderr" == *'this needs a confirmation: run it in a terminal, or add --yes'* ]]
  refute grep -q '^docker stop' "$FAKE_DIR/calls.log"
  [ -f "$FAKE_DIR/obj/container/$orphan" ]
  [ ! -s "$FAKE_DIR/journal" ]
}

@test "stop-all: nothing running says so and writes no journal line" {
  project alice a
  run --separate-stderr admin stop-all alice --yes
  assert_status 0
  [ "$output" = 'no project is running' ]
  [ ! -s "$FAKE_DIR/journal" ]
}

@test "stop-all: a failing stop is named and exits 1; the other projects are still stopped" {
  project alice a true
  project alice b true
  echo 'Error response from daemon: cannot stop container' >"$FAKE_DIR/fail.fnkcsh-alice-a"
  run --separate-stderr admin stop-all alice --yes
  assert_status 1
  [[ "$output" == *'alice: stopped b'* ]]
  [[ "$stderr" == *'could not stop alice: a: docker stop: Error response from daemon: cannot stop container'* ]] ||
    [[ "$stderr" == *'could not stop alice: a: '*'cannot stop container'* ]]
  [[ "$stderr" == *'1 project(s) could not be stopped'* ]]
  grep -q 'command=admin-stop-all stopped=alice/b failed=.*result=error' "$FAKE_DIR/journal"
  : >"$FAKE_DIR/fail.docker"
  run --separate-stderr admin stop-all --all-users --yes
  assert_status 1
  [[ "$stderr" == *'Cannot connect to the Docker daemon'* ]]
}

@test "stop-all: usage: a user and --all-users together, neither, or an invalid user name" {
  run --separate-stderr admin stop-all alice --all-users --yes
  assert_status 1
  [[ "$stderr" == *'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all'* ]]
  run --separate-stderr admin stop-all --yes
  assert_status 1
  run --separate-stderr admin stop-all 'a;b' --yes
  assert_status 1
  refute grep -q '^docker' "$FAKE_DIR/calls.log"
}
