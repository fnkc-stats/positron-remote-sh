#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats' run --separate-stderr
# server/volume-backup.sh with fake docker, restic, fnkc-ctl (the image resolver) and getent. The tests run as the
# gateway account (getent says so), so the script takes its locks in this test's lock directory.

bats_require_minimum_version 1.5.0

IMAGE="ghcr.io/fnkc-stats/r-env@sha256:$(printf 'a%.0s' {1..64})"
ID="sha256:$(printf 'b%.0s' {1..64})"
VOL=fnkcsh-anna-thesis-project
TARGET=fnkcsh.restore.anna-thesis-2026-11-23
ARCHIVE=/fnkcsh-anna-thesis-project.tar

setup() {
  load '../helpers/common'
  setup_fakes getent restic fnkc-ctl
  HOME_DIR="$BATS_TEST_TMPDIR/home"
  CONF="$BATS_TEST_TMPDIR/agent.json"
  LOCKS="$BATS_TEST_TMPDIR/locks"
  mkdir -p -- "$HOME_DIR"
  jq -n --arg l "$LOCKS" '{lockDir: $l}' >"$CONF"
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$HOME_DIR:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  fake_reply -o "$ID" -- fnkc-ctl admin resolve-image
  export RESTIC_REPOSITORY=/srv/restic FNKC_CTL="$FAKE_BIN/fnkc-ctl" CONF LOCKS
}

vb() { bash "$REPO_ROOT/server/volume-backup.sh" --agent-config "$CONF" "$@"; }

# helper <cap...> -- <mount> <entrypoint> <args...>: the expected helper argv after "docker run"
helper() {
  local -a caps=()
  while [[ "$1" != -- ]]; do
    caps+=(--cap-add "$1")
    shift
  done
  shift
  printf '%s\n' --rm --pull never --network none --read-only --memory 256m --cpus 1 --pids-limit 64 --cap-drop ALL \
    --security-opt no-new-privileges "${caps[@]}" --mount "$1" --entrypoint "$2" -- "$ID"
}

backup_ok() {
  fake_reply -o '[{}]' -- docker volume inspect
  fake_reply -o '' -- docker ps
  fake_reply -- restic backup
}

restore_ok() {
  fake_reply -s 1 -- docker volume inspect
  fake_reply -- docker info
  fake_reply -- docker volume create
  fake_reply -- docker volume rm
  fake_reply -o 'archive-bytes' -- restic dump
  fake_reply -- docker run
  touch -- "$(fake_dir docker run)/capture-stdin"
}

@test "backup: restic saves the read-only helper's tar of the volume, by the resolved image ID, under the project lock" {
  backup_ok
  # The project lock is held while restic runs: another open of the lock file cannot take it.
  printf '#!/bin/bash\nflock -n %q true && { echo "lock not held" >&2; exit 3; }\nexit 0\n' \
    "$LOCKS/project-anna-thesis.kernel" >"$(fake_dir restic backup)/run"
  chmod +x -- "$(fake_dir restic backup)/run"
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 0
  assert_called fnkc-ctl admin resolve-image --account fnkcsh --agent-config "$CONF" -- "$IMAGE"
  assert_called docker volume inspect -- "$VOL"
  assert_called docker ps -q --filter "volume=$VOL"
  mapfile -t h < <(helper DAC_OVERRIDE -- "type=volume,source=$VOL,target=/source,readonly" tar)
  assert_called restic backup --stdin-from-command --stdin-filename "$VOL.tar" --tag fnkcsh --tag "$VOL" -- \
    docker run "${h[@]}" -C /source -cpf - .
  [[ "$(stat -c %a -- "$LOCKS")" == 700 ]]
}

@test "backup: data, library and extensions volumes lock their own project" {
  backup_ok
  local v
  for v in fnkcsh-anna-my-proj.v2-data fnkcsh-anna-my-proj.v2-library fnkcsh-ext-anna-my-proj.v2-x64-0123456789ab \
    fnkcsh-ext-anna-my-proj.v2-arm64-0123456789ab fnkcsh-ext-p-project; do
    run vb backup "$v" "$IMAGE"
    assert_status 0
  done
  [[ -f "$LOCKS/project-anna-my-proj.v2.kernel" && -f "$LOCKS/project-ext-p.kernel" ]]
  [[ "$(find "$LOCKS" -type f | wc -l)" == 2 ]]
}

@test "backup refuses anything but a project's volume, before any command runs" {
  local v
  for v in fnkc-anna-thesis-project fnkcsh.restore.anna-x fnkcsh-anna-thesis-net fnkcsh-anna-thesis \
    fnkcsh-Anna-thesis-project fnkcsh-anna-thesis-other fnkcsh-ext-anna-thesis-x64-0123 'fnkcsh-anna-the sis-project' \
    "fnkcsh-anna-thesis-project
x" fnkcsh-anna-..-project ''; do
    run --separate-stderr vb backup "$v" "$IMAGE"
    assert_status 2
    [[ "$stderr" == *"Back up only a project's volume"* ]]
  done
  for v in ghcr.io/fnkc-stats/r-env:latest "${IMAGE}0" "-$IMAGE"; do
    run vb backup "$VOL" "$v"
    assert_status 2
  done
  run vb backup -x "$IMAGE"
  assert_status 2
  run vb backup "$VOL"
  assert_status 2
  run vb backup "$VOL" "$IMAGE" extra
  assert_status 2
  run vb copy "$VOL" "$IMAGE"
  assert_status 2
  run vb
  assert_status 2
  [[ ! -s "$FAKE_DIR/calls.log" ]]
}

@test "backup needs restic and RESTIC_REPOSITORY" {
  backup_ok
  RESTIC_REPOSITORY='' run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 2
  [[ "$stderr" == *RESTIC_REPOSITORY* ]]
  rm -- "$FAKE_BIN/restic"
  [[ ! -e /usr/bin/restic && ! -e /bin/restic ]] || skip "restic is installed on this machine"
  PATH="$FAKE_BIN:/usr/bin:/bin" run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 2
  [[ "$stderr" == *'Install restic'* ]]
  refute_called docker
}

@test "backup refuses an image the resolver refuses, or anything but an image ID from it" {
  backup_ok
  fake_reply -e 'fnkc-ctl-sh: the tag now names another image; refusing it' -s 1 -- fnkc-ctl admin resolve-image
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'the tag now names another image'* && "$stderr" == *"cannot be used for the helper"* ]]
  rm -r -- "$(fake_dir fnkc-ctl admin resolve-image)"
  fake_reply -o "fnkcsh.local/ghcr.io/fnkc-stats/r-env:sha256-$(printf 'a%.0s' {1..64})" -- fnkc-ctl admin resolve-image
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'unexpected image ID'* ]]
  refute_called docker
  refute_called restic
}

@test "backup refuses a volume a container uses, and a missing volume" {
  backup_ok
  fake_reply -o 0123456789ab -- docker ps
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'Stop all containers using this volume'* ]]
  fake_reply -o '' -s 1 -e 'Cannot connect to the Docker daemon' -- docker ps
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'cannot list the containers'* ]]
  fake_reply -s 1 -e 'Error: no such volume' -- docker volume inspect
  run vb backup "$VOL" "$IMAGE"
  assert_status 1
  refute_called restic
}

@test "backup: a failed helper or restic run fails the backup" {
  backup_ok
  fake_reply -s 1 -e 'producer-failed' -- restic backup
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *producer-failed* && "$stderr" == *'no snapshot was saved'* ]]
}

@test "FNKC_* variables from the caller other than FNKC_CTL change nothing" {
  backup_ok
  FNKC_LIB=/nonexistent FNKC_CORE_LOADED=1 FNKC_USERS_LOADED=1 FNKC_LOCK_DIR="$BATS_TEST_TMPDIR/other" \
    FNKC_LOG_TAG=x run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 0
  [[ -f "$LOCKS/project-anna-thesis.kernel" && ! -e "$BATS_TEST_TMPDIR/other" ]]
}

@test "restore refuses any target outside fnkcsh.restore.<name>, before any command runs" {
  local t
  for t in "$VOL" fnkcsh-restore-thesis-project fnkcsh-ext-anna-thesis-x64-0123456789ab fnkc.restore.anna-x \
    fnkcsh.restore. fnkcsh.restore.-x fnkcsh.restore..x 'fnkcsh.restore.a/b' 'fnkcsh.restore.a b' "fnkcsh.restore.a
b" "fnkcsh.restore.$(printf 'a%.0s' {1..129})"; do
    run --separate-stderr vb restore abcd1234 "$ARCHIVE" "$t" "$IMAGE"
    assert_status 2
    [[ "$stderr" == *'fnkcsh.restore.'* ]]
  done
  [[ ! -s "$FAKE_DIR/calls.log" ]]
}

@test "restore refuses a snapshot or archive that is not one, before any command runs" {
  local s a
  for s in -abcd1234 latest abc ABCD1234 'abcd1234 x'; do
    run vb restore "$s" "$ARCHIVE" "$TARGET" "$IMAGE"
    assert_status 2
  done
  for a in fnkcsh-anna-thesis-project.tar /../etc/shadow /a/../b '/a b' -x / "/a
b"; do
    run vb restore abcd1234 "$a" "$TARGET" "$IMAGE"
    assert_status 2
  done
  run vb restore abcd1234 "$ARCHIVE" "$TARGET"
  assert_status 2
  [[ ! -s "$FAKE_DIR/calls.log" ]]
}

@test "restore: a new labelled staging volume, filled by the capability-limited helper from restic dump" {
  restore_ok
  run --separate-stderr vb restore abcd1234 "$ARCHIVE" "$TARGET" "$IMAGE"
  assert_status 0
  [[ "$output" == "Restored into $TARGET;"* ]]
  assert_called fnkc-ctl admin resolve-image --account fnkcsh --agent-config "$CONF" -- "$IMAGE"
  assert_called docker volume create --label "fnkcsh.restore=abcd1234:$ARCHIVE" -- "$TARGET"
  assert_called restic dump -- abcd1234 "$ARCHIVE"
  mapfile -t h < <(helper CHOWN FOWNER DAC_OVERRIDE -- "type=volume,source=$TARGET,target=/restore" sh)
  assert_called docker run -i "${h[@]}" -c 'tar -C /restore -xpf - && find /restore -xdev -perm /6000 -exec chmod ug-s {} +'
  [[ "$(cat "$FAKE_DIR"/stdin.*)" == archive-bytes ]]
  refute grep -q 'volume rm' "$FAKE_DIR/calls.log"
  [[ -f "$LOCKS/restore-anna-thesis-2026-11-23.kernel" ]]
}

@test "restore never touches an existing target" {
  restore_ok
  fake_reply -o '[{}]' -s 0 -- docker volume inspect
  run --separate-stderr vb restore abcd1234 "$ARCHIVE" "$TARGET" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'already exists'* ]]
  refute grep -qE 'volume (create|rm)|docker run' "$FAKE_DIR/calls.log"
  refute_called restic
}

@test "restore: a failed helper or restic dump removes the volume it created, so the command can be retried" {
  restore_ok
  fake_reply -s 2 -e 'tar: Unexpected EOF' -- docker run
  run --separate-stderr vb restore abcd1234 "$ARCHIVE" "$TARGET" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'Restore failed'* ]]
  assert_called docker volume rm -- "$TARGET"

  : >"$FAKE_DIR/calls.log"
  fake_reply -- docker run
  fake_reply -s 1 -e 'Fatal: path "/no-such.tar" not found in snapshot' -- restic dump
  run --separate-stderr vb restore abcd1234 /no-such.tar "$TARGET" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'Restore failed'* ]]
  assert_called docker volume rm -- "$TARGET"

  : >"$FAKE_DIR/calls.log"
  fake_reply -s 1 -- docker volume rm
  run --separate-stderr vb restore abcd1234 /no-such.tar "$TARGET" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *"Remove the incomplete volume $TARGET before retrying"* ]]
}

@test "restore: a refused image or a failed volume create leaves nothing behind" {
  restore_ok
  fake_reply -s 1 -- fnkc-ctl admin resolve-image
  run vb restore abcd1234 "$ARCHIVE" "$TARGET" "$IMAGE"
  assert_status 1
  refute_called docker
  fake_reply -o "$ID" -s 0 -- fnkc-ctl admin resolve-image
  fake_reply -s 1 -- docker volume create
  run vb restore abcd1234 "$ARCHIVE" "$TARGET" "$IMAGE"
  assert_status 1
  refute_called restic
}

@test "only root or the gateway account may run it" {
  backup_ok
  fake_reply -o "fnkcsh:x:$(($(id -u) + 1)):$(id -g)::$HOME_DIR:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  mkdir -p -- "$LOCKS"
  run --separate-stderr vb backup "$VOL" "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'must run as root'* ]]
  refute_called docker
}
