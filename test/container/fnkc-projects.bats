#!/usr/bin/env bats
# container/fnkc-projects.sh: init (clone at a commit, hostile input, retries), data, run leases, snapshot, unlock,
# busy. git and flock are the real ones unless a test fakes them.

setup() {
  load '../helpers/common'
  P="$REPO_ROOT/container/fnkc-projects.sh"
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME/proj"
  export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=t GIT_CONFIG_KEY_1=user.email \
    GIT_CONFIG_VALUE_1=t@example.invalid GIT_CONFIG_KEY_2=init.defaultBranch GIT_CONFIG_VALUE_2=main
  SRC="$BATS_TEST_TMPDIR/src"
  git init -q "$SRC"
  echo one >"$SRC/a.txt"
  echo hidden >"$SRC/.hidden"
  git -C "$SRC" add -A
  git -C "$SRC" commit -qm one
  REV="$(git -C "$SRC" rev-parse HEAD)"
  echo two >"$SRC/a.txt"
  git -C "$SRC" commit -qam two
}

@test "init refuses hostile arguments before any git or flock call" {
  setup_fakes git flock
  local bad
  for bad in '../x' '.hidden' '-x' 'a b' $'a\nb' 'ä'; do
    run "$P" init "$bad" "$REV" "$SRC"
    assert_status 2
  done
  run "$P" init proj "${REV:0:39}" "$SRC"
  assert_status 2
  run "$P" init proj "$REV" '--upload-pack=touch /tmp/x'
  assert_status 2
  run "$P" init proj "$REV" $'https://h/r\nx'
  assert_status 2
  run "$P" init proj "$REV"
  assert_status 2
  refute_called git
  refute_called flock
}

@test "init clones at the commit, promotes dotfiles, and a second init only checks" {
  run "$P" init proj "$REV" "$SRC"
  assert_status 0
  [[ "$(git -C "$HOME/proj" rev-parse HEAD)" == "$REV" ]]
  [[ "$(git -C "$HOME/proj" branch --show-current)" == main ]]
  [[ "$(cat "$HOME/proj/a.txt")" == one && -f "$HOME/proj/.hidden" ]]
  [[ ! -e "$HOME/proj/.fnkc-init" && ! -e "$HOME/proj/.fnkc-init-done" ]]
  run "$P" init proj "$REV" "$SRC"
  assert_status 0
  run "$P" init proj "$REV" "$SRC.other"
  assert_status 1
  assert_output_contains 'repository mismatch'
}

@test "init refuses a project directory with files in it, and a staged init of another revision" {
  echo mine >"$HOME/proj/notes.txt"
  run "$P" init proj "$REV" "$SRC"
  assert_status 1
  assert_output_contains 'project directory is not empty'
  [[ "$(cat "$HOME/proj/notes.txt")" == mine ]]

  rm "$HOME/proj/notes.txt"
  mkdir -p "$HOME/proj/.fnkc-init"
  : >"$HOME/proj/.fnkc-init/ready"
  printf '%s\n%s\n' "$SRC" "$(git -C "$SRC" rev-parse HEAD)" >"$HOME/proj/.fnkc-init/request"
  run "$P" init proj "$REV" "$SRC"
  assert_status 1
  assert_output_contains 'belongs to another repository or revision'
}

@test "init surfaces a failed clone and leaves only staging data" {
  run "$P" init proj "$REV" "$BATS_TEST_TMPDIR/missing"
  assert_status 128
  [[ -z "$(find "$HOME/proj" -mindepth 1 -maxdepth 1 ! -name .fnkc-init)" ]]
  run "$P" init proj "$REV" "$SRC"
  assert_status 0
  [[ "$(git -C "$HOME/proj" rev-parse HEAD)" == "$REV" ]]
}

@test "data tells none, locked and unlocked apart, also for odd file names" {
  cd "$SRC"
  run "$P" data
  assert_output_contains none
  printf 'x\n' >"odd 'name.csv"
  echo '*.csv filter=git-crypt' >.gitattributes
  git add -A
  git commit -qm crypt
  run "$P" data
  [[ "$output" == locked ]]
  mkdir -p .git/git-crypt/keys
  : >.git/git-crypt/keys/default
  run "$P" data
  [[ "$output" == unlocked ]]
}

@test "run holds a lease while the command runs, passes its status and removes the lease" {
  run "$P" run bash -c 'ls /tmp/fnkc-jobs; exit 7'
  assert_status 7
  [[ "$output" =~ ^[0-9]+$ ]]
  [[ ! -e "/tmp/fnkc-jobs/$output" ]]
  run "$P" run
  assert_status 2
}

@test "snapshot needs a valid project and runs snapshot.R under the environment lock" {
  setup_fakes Rscript
  printf '#!/usr/bin/env bash\necho "action=$FNKC_RENV_ACTION $*"\n' >"$(fake_dir Rscript)/run"
  chmod +x "$(fake_dir Rscript)/run"
  FNKC_PROJECT='../etc' run "$P" snapshot
  assert_status 1
  refute_called Rscript
  mkdir -p "$HOME/proj/renv"
  FNKC_PROJECT=proj run "$P" snapshot
  assert_status 0
  [[ "$output" == 'action=snapshot /usr/local/lib/fnkc/snapshot.R' ]]
}

@test "unlock removes a key file in the project folder even when git-crypt fails" {
  setup_fakes git-crypt
  fake_reply -s 1 -e 'git-crypt: boom' -- git-crypt unlock
  cd "$SRC"
  printf 'GITCRYPTKEY\0\0\0rest' >key.bin
  run "$P" unlock key.bin
  assert_status 1
  assert_output_contains 'Removed key.bin from the project folder'
  [[ ! -e "$SRC/key.bin" ]]
  assert_called git-crypt unlock "$SRC/key.bin"
}

@test "busy lists a process of the user that uses CPU, with its command line" {
  bash -c 'while :; do :; done' &
  local spin=$!
  run "$P" busy
  kill "$spin"
  assert_status 0
  [[ "$output" =~ (^|$'\n')"$spin "[0-9]+" bash -c while" ]]
}

@test "an unknown command is refused" {
  run "$P" frobnicate
  assert_status 2
  assert_output_contains 'commands: init'
}
