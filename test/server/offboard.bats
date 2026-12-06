#!/usr/bin/env bats
# shellcheck disable=SC2154 # output and stderr are set by bats' run
# The offboarding check of `admin remove-user` (server/lib/offboard.sh, server/admin/remove-user.sh) with a fake
# docker: work not on Gitea refuses and changes nothing, a project that cannot be inspected is "not checked", the
# inspection holds the project lock (a start waits), a project opened after the check is stopped and named, docker
# failures surface, --lose-work and an already revoked user skip the check.

bats_require_minimum_version 1.5.0

KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyzgwIWV9ejTLZoo+ZZhtojfQhlG/O91bCQiNecT28P alice@laptop'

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
  export HOME_DIR LOCKS CONF
  admin add-user alice "$KEY"
  : >"$FAKE_DIR/journal"
  : >"$FAKE_DIR/calls.log"
  fake_docker
}

admin() {
  local sub="$1"
  shift
  bash "$REPO_ROOT/server/admin/$sub.sh" --account fnkcsh --agent-config "$CONF" "$@"
}

# The fake docker: objects in $FAKE_DIR/obj/<kind>/<name>; `ps` and `volume ls` list them by name (the filters are
# ignored: find_owned checks ownership itself). The read helper (`run`) answers for the project whose volume it
# mounts at /work: $FAKE_DIR/helper.<project> (else a clean checkout), or fails with $FAKE_DIR/fail.<project>; it
# records whether that project's lock was held, and $FAKE_DIR/open.<project> makes the project run from then on (an
# open right after the check). `stop` stops the container.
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
    f="$o/$kind/$n"
    if [[ -f "$f" ]]; then found+=("$f"); else
      echo "Error: No such object: $n" >&2
      rc=1
    fi
  done
  if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
  exit "$rc"
}
running() { jq -c --argjson r "$2" '.State.Running = $r' "$o/container/$1" >"$o/container/$1.new" && mv -- "$o/container/$1.new" "$o/container/$1"; }
helper() {
  local a p=''
  for a in "$@"; do
    [[ "$a" != fnkcsh-alice-*-project:/work:ro ]] || { p="${a#fnkcsh-alice-}"; p="${p%-project:/work:ro}"; }
  done
  if flock -n "$LOCKS/project-alice-$p.kernel" true; then echo "unlocked $p" >>"$FAKE_DIR/locks.log"; else
    echo "locked $p" >>"$FAKE_DIR/locks.log"
  fi
  if [[ -e "$FAKE_DIR/slow" ]]; then # how many helpers run at once
    mkdir -p -- "$FAKE_DIR/active"
    : >"$FAKE_DIR/active/$p"
    sleep 1
    ls -- "$FAKE_DIR/active" | wc -l >>"$FAKE_DIR/at-once"
    rm -f -- "$FAKE_DIR/active/$p"
  fi
  [[ ! -e "$FAKE_DIR/open.$p" ]] || running "fnkcsh-alice-$p" true
  if [[ -e "$FAKE_DIR/check-start.$p" ]]; then
    if [[ -e "$FAKE_DIR/start-done" ]]; then echo "$p done"; else echo "$p running"; fi >"$FAKE_DIR/start-seen"
  fi
  if [[ -e "$FAKE_DIR/fail.$p" ]]; then
    cat -- "$FAKE_DIR/fail.$p" >&2
    exit 1
  fi
  if [[ -e "$FAKE_DIR/helper.$p" ]]; then cat -- "$FAKE_DIR/helper.$p"; else
    printf '%s\n' @@fnkc:content "$(printf 'f%.0s' {1..64})  -" @@fnkc:branch main @@fnkc:remotes x \
      @@fnkc:unpushed 0 @@fnkc:status
  fi
}
[[ ! -e "$FAKE_DIR/fail.docker" ]] || { echo 'Cannot connect to the Docker daemon' >&2; exit 1; }
case "$1 ${2-}" in
  'ps -a' | 'ps -aq') ls -- "$o/container"; exit 0 ;;
  'volume ls') ls -- "$o/volume"; exit 0 ;;
  'image ls') exit 0 ;; # no environment image: a project without volumes needs no helper
  'container inspect' | 'volume inspect' | 'network inspect') inspect "$1" "${@:4}" ;;
  'diff --') exit 0 ;;
  'rm -f') exit 0 ;;
  'stop --time') running "${*: -1}" false; echo "${*: -1}"; exit 0 ;;
  run*) helper "$@"; exit ;;
esac
echo "fake docker: unexpected call: $*" >&2
exit 99
EOF
  chmod +x -- "$FAKE_DIR/docker/run"
}

# project <name> [running] [labels-json]: a container with its project volume.
project() {
  local id
  id="$(printf '%s' "$1" | sha256sum)"
  jq -cn --arg n "/fnkcsh-alice-$1" --arg p "$1" --arg id "${id%% *}" --argjson r "${2:-false}" \
    --arg img "sha256:$(printf 'a%.0s' {1..64})" --argjson l "${3:-null}" '
    {Id: $id, Name: $n, Image: $img, State: {Running: $r},
     Config: {Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": $p})}}' \
    >"$FAKE_DIR/obj/container/fnkcsh-alice-$1"
  volume "fnkcsh-alice-$1-project" "$1"
}
volume() { # volume <name> <project> [labels-json]
  jq -cn --arg n "$1" --arg p "$2" --argjson l "${3:-null}" \
    '{Name: $n, Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": $p})}' \
    >"$FAKE_DIR/obj/volume/$1"
}
unpushed() { # unpushed <project>: two commits not on Gitea and a changed file
  printf '%s\n' @@fnkc:content "$(printf 'f%.0s' {1..64})  -" @@fnkc:branch main @@fnkc:remotes x @@fnkc:unpushed 2 \
    'abc1234 one' 'def5678 two' @@fnkc:status ' M R/a.R' '?? new file.csv' >"$FAKE_DIR/helper.$1"
}
key_kept() { [ -f "$BATS_TEST_TMPDIR/keys/alice.pub" ] && grep -q 'fnkc-ctl-sh:alice$' "$HOME_DIR/.ssh/authorized_keys"; }
no_call() { refute grep -q "^docker $1 " "$FAKE_DIR/calls.log"; }
key_gone() { [ ! -e "$BATS_TEST_TMPDIR/keys/alice.pub" ] && ! grep -q 'fnkc-ctl-sh:alice$' "$HOME_DIR/.ssh/authorized_keys"; }

@test "offboard: all work on Gitea: every project is inspected under its lock, then the key goes" {
  project a
  project 'b.x'
  project bob-like
  # Not alice's: bob's project, and a name that only starts like hers.
  jq -cn '{Name: "/fnkcsh-bob-a", Config: {Labels: {}}, State: {Running: true}}' >"$FAKE_DIR/obj/container/fnkcsh-bob-a"
  volume fnkcsh-alicex-a-project a
  SUDO_USER=admin1 run --separate-stderr admin remove-user alice
  assert_status 0
  # Then what is left of alice, as admin projects shows it.
  [ "$output" = "alice revoked; containers stopped, volumes kept for you to decide
  a: unknown; volumes fnkcsh-alice-a-project
  b.x: unknown; volumes fnkcsh-alice-b.x-project
  bob-like: unknown; volumes fnkcsh-alice-bob-like-project
See what deleting one would lose: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project alice <project>" ]
  key_gone
  [ "$(sort "$FAKE_DIR/locks.log")" = $'locked a\nlocked b.x\nlocked bob-like' ]
  no_call stop
  run cat "$FAKE_DIR/journal"
  [[ "$output" == "fnkc-ctl-sh user.info user=alice command=admin-remove-user by=admin1 key=SHA256:"*" ms="*" result=ok"* ]]
  [[ "$output" != *lostWork* && "$output" != *unverified* ]]
}

@test "offboard: unpushed work, a running project and a restored archive refuse; nothing changes" {
  project a
  project b true
  project c
  project d
  unpushed a
  volume fnkcsh-alice-d-data d '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "d", "fnkcsh.restore": "x"}'
  run --separate-stderr admin remove-user alice
  assert_status 1
  [ "$output" = "alice's work that is not on Gitea, or could not be checked:
  a: 2 commits not pushed to Gitea; 1 file with uncommitted changes; 1 untracked file or folder
  b: not checked: b is running: stop it first
  d: not checked: refusing volume fnkcsh-alice-d-data: it holds a restored archive (label fnkcsh.restore), not the project's own data; ask an administrator to inspect and remove it (docs/operations.md, restore)
Details: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project alice <project>" ]
  [[ "$stderr" == *"not revoked: ask alice to push the work to Gitea and stop the running projects (or stop them: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all alice), then run this again; or add --lose-work"* ]]
  key_kept
  no_call stop
  run cat "$FAKE_DIR/journal"
  [[ "$output" == *"user.warning user=alice command=admin-remove-user key=SHA256:"*" unverified=a,b,d ms="*'result=error error="not revoked: work not on Gitea or not checked"'* ]]
}

@test "offboard: lostWork's wording for each kind of loss, singular and plural" {
  lost() {
    bash -c 'set -euo pipefail; source "$FNKC_LIB/config.sh"; config_require "$1"
      source "$FNKC_LIB/offboard.sh"; offboard_lost' _ "$CONF" <<<"$1"
  }
  [ -z "$(lost '{"outside": [], "git": {"unpushedCount": 0, "stashes": [], "changed": [], "untracked": [], "ignored": []}}')" ]
  [ -z "$(lost '{"outside": []}')" ]
  [ "$(lost '{"outside": ["x"], "git": {"error": "git failed", "unpushedCount": 1, "noRemoteRefs": true,
    "stashes": ["s"], "changed": [1, 2], "untracked": [1], "ignored": [1, 2, 3]}}')" = "the checkout could not be read (git failed): everything in the project folder
1 commit not pushed to Gitea (the checkout has never seen Gitea’s branches)
1 stash
2 files with uncommitted changes
1 untracked file or folder
3 files and folders ignored by .gitignore (never pushed)
1 file or folder in the container’s home, outside the project folder" ]
  [ "$(lost '{"outside": ["x", "y"], "git": {"missing": true, "topLevel": ["a"], "stashes": ["s", "t"], "changed": [],
    "untracked": [1, 2], "ignored": []}}')" = "the project folder is not a git checkout: 1 entry in it
2 stashes
2 untracked files and folders
2 files and folders in the container’s home, outside the project folder" ]
}

@test "offboard: open vs offboard: each inspection holds the project lock; one opened after the check is stopped and named" {
  project a
  project b
  : >"$FAKE_DIR/open.b"
  run --separate-stderr admin remove-user alice
  assert_status 0
  [ "$(head -n 2 <<<"$output")" = $'stopped: b\nalice revoked; containers stopped, volumes kept for you to decide' ]
  [[ "$stderr" == *"warning: opened after the check: b; see what is not on Gitea: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project alice <project>"* ]]
  key_gone
  [ "$(sort "$FAKE_DIR/locks.log")" = $'locked a\nlocked b' ]
  assert_called docker stop --time 90 -- fnkcsh-alice-b
  grep -q ' stopped=b ' "$FAKE_DIR/journal"
}

@test "offboard: open vs offboard: the inspection waits for a start that holds the project lock" {
  project a
  # A start of a holds its project lock for a moment; the inspection of a must come after it, never alongside.
  flock "$LOCKS/project-alice-a.kernel" bash -c 'sleep 2; : >"$1"' _ "$FAKE_DIR/start-done" &
  local start_pid=$!
  sleep 0.5
  # The helper notes whether the start had finished when it ran.
  : >"$FAKE_DIR/check-start.a"
  run --separate-stderr admin remove-user alice
  wait "$start_pid"
  assert_status 0
  key_gone
  [ "$(cat "$FAKE_DIR/start-seen")" = 'a done' ]
}

@test "offboard: a docker failure surfaces: a helper that fails is not checked, a listing that fails ends the command" {
  project a
  project b
  printf 'docker: Error response from daemon: no space left on device\n' >"$FAKE_DIR/fail.a"
  run --separate-stderr admin remove-user alice
  assert_status 1
  [[ "$output" == *"  a: not checked: could not read the project's volumes: docker: Error response from daemon: no space left on device"* ]]
  [[ "$output" != *'  b:'* ]]
  key_kept

  : >"$FAKE_DIR/fail.docker"
  : >"$FAKE_DIR/journal"
  run --separate-stderr admin remove-user alice
  assert_status 1
  [[ "$stderr" == *'Cannot connect to the Docker daemon'* ]]
  key_kept
  grep -q 'result=error error="failed (exit status 1)"' "$FAKE_DIR/journal"
}

@test "offboard: --lose-work and an already revoked user skip the check" {
  project a
  unpushed a
  run --separate-stderr admin remove-user alice --lose-work
  assert_status 0
  key_gone
  [ ! -e "$FAKE_DIR/locks.log" ]
  no_call run
  # A second run (after a failed stop) only stops, without the check.
  project a true
  run --separate-stderr admin remove-user alice
  assert_status 0
  [ "$(head -n 2 <<<"$output")" = $'stopped: a\nalice revoked; containers stopped, volumes kept for you to decide' ]
  [[ "$stderr" != *'opened after the check'* ]]
  no_call run
}

@test "offboard: projects are found by name, owned or not, two inspected at a time, reported in order" {
  project p1
  project p2
  project p3
  # Under alice's name but without her labels: not hers, so the inspection refuses it, and it is not missed.
  volume fnkcsh-alice-p4-project p4 '{}'
  # A stale container alone: checked as a project (nothing in it to lose), never refused.
  jq -cn '{Id: ("5" * 64), Name: "/fnkcsh.stale.alice.p6", Config: {Labels: {"fnkcsh.managed": "1",
    "fnkcsh.user": "alice", "fnkcsh.project": "p6"}}, State: {Running: false}}' >"$FAKE_DIR/obj/container/fnkcsh.stale.alice.p6"
  # A recovery container alone.
  jq -cn '{Name: "/fnkcsh.recovery.alice.p5", Config: {Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice",
    "fnkcsh.project": "p5"}}, State: {Running: false}}' >"$FAKE_DIR/obj/container/fnkcsh.recovery.alice.p5"
  unpushed p3
  unpushed p1
  : >"$FAKE_DIR/slow"
  run --separate-stderr admin remove-user alice
  [ "$(sort -n "$FAKE_DIR/at-once" | tail -n 1)" = 2 ]
  assert_status 1
  [ "$(grep -c '^  p' <<<"$output")" = 4 ]
  [[ "$(grep '^  p' <<<"$output" | cut -d: -f1 | tr '\n' ' ')" == '  p1   p3   p4   p5 ' ]]
  [[ "$output" == *"  p4: not checked: refusing volume not owned by this user/project: fnkcsh-alice-p4-project"* ]]
  [[ "$output" == *"  p5: not checked: a recovery container fnkcsh.recovery.alice.p5 exists; reopen the project to recover it before removal"* ]]
  key_kept
}
