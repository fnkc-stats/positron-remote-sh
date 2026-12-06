#!/usr/bin/env bats
# container/entrypoint.sh: command mode, environment checks, key, mount owners, R setup, identity, autosave, run state,
# and main: no sshd, the ready marker after the setup, a clean end on TERM.
# The steps run as functions of the sourced script, with its paths moved into the test's directory.

setup() {
  load '../helpers/common'
  setup_fakes install chown chmod stat R runuser ssh-keygen sshd
  fake_reply -- install
  fake_reply -- chown
  fake_reply -- chmod
  E="$REPO_ROOT/container/entrypoint.sh"
  H="$BATS_TEST_TMPDIR/home"
  mkdir -p "$H"
  KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAbc alice@laptop'
  HEX="sha256:$(printf '0%.0s' {1..64})"
}

# step <function...>: source the entrypoint in a fresh bash, point its paths at the test directory, run the functions
step() {
  bash -c 'source "$1"; H="$2"; FNKC_LIB_DIR="$3/lib"; ETC_ENVIRONMENT="$3/environment"; RUN_DIR="$3/run"; for f in "${@:4}"; do "$f"; done' \
    step "$E" "$H" "$BATS_TEST_TMPDIR" "$@"
}

@test "entrypoint with arguments runs them and nothing else" {
  run "$E" printf '%s|' a 'b c'
  assert_status 0
  [[ "$output" == 'a|b c|' ]]
  refute_called install
}

@test "entrypoint refuses environment values that could add lines or escape paths, before any change" {
  local bad long
  long="$(printf 'a%.0s' {1..947})/r-env@$HEX" # 1025 bytes, one over the gateway's cap
  for bad in "SSH_PUBLIC_KEY=$KEY"$'\nssh-rsa AAAA evil' 'SSH_PUBLIC_KEY=command="x" ssh-rsa AAAA' \
    'FNKC_PROJECT=../etc' 'FNKC_PROJECT=-x' "FNKC_IMAGE_DIGEST=$HEX" 'FNKC_IMAGE_DIGEST=r-env@sha256:abc' \
    "FNKC_IMAGE_DIGEST=r-env@sha256:$(printf 'A%.0s' {1..64})" "FNKC_IMAGE_DIGEST=R-env@$HEX" \
    "FNKC_IMAGE_DIGEST=r env@$HEX" "FNKC_IMAGE_DIGEST=r-env@$HEX"$'\nPATH=/tmp' "FNKC_IMAGE_DIGEST=r-env@$HEX " \
    "FNKC_IMAGE_DIGEST=$long" 'FNKC_CRAN_MIRROR=https://m/CRAN/'$'\nR_LIBS=/tmp' 'FNKC_CRAN_MIRROR=http://m/CRAN/'; do
    run env "$bad" "$E"
    assert_status 1
    assert_output_contains 'fnkc-entrypoint: invalid'
  done
  refute_called install
  refute_called chown
  export SSH_PUBLIC_KEY="$KEY" FNKC_PROJECT=p.1 FNKC_IMAGE_DIGEST="ghcr.io/fnkc-stats/r-env@$HEX"
  export FNKC_CRAN_MIRROR=https://mirror.truenetwork.ru/CRAN/
  run step check_env
  assert_status 0
  FNKC_IMAGE_DIGEST="${long:1}" run step check_env # exactly 1024 bytes
  assert_status 0
}

@test "setup_key writes the key alone, with owner and modes; no key is a warning" {
  mkdir -p "$H/.ssh"
  SSH_PUBLIC_KEY="$KEY" run step setup_key
  assert_status 0
  [[ "$(cat "$H/.ssh/authorized_keys")" == "$KEY" ]]
  assert_called install -d -m 700 -o analyst -g analyst -- "$H/.ssh"
  assert_called chmod 600 -- "$H/.ssh/authorized_keys"
  rm "$H/.ssh/authorized_keys"
  run step setup_key
  assert_status 0
  assert_output_contains 'no authorized_keys'
}

@test "setup_key surfaces a failed install" {
  fake_reply -s 1 -e 'install: boom' -- install
  SSH_PUBLIC_KEY="$KEY" run step setup_key
  assert_status 1
  [[ ! -e "$H/.ssh/authorized_keys" ]]
}

@test "fix_mounts gives root-owned mount points to analyst, only those that exist" {
  fake_reply -o 0 -- stat
  mkdir -p "$H/.positron-server" "$H/proj"
  FNKC_PROJECT=proj run step fix_mounts
  assert_status 0
  assert_called chown -- analyst:analyst "$H/.positron-server"
  assert_called chown -- analyst:analyst "$H/proj"
  refute grep -q 'positron-server/data' "$FAKE_DIR/calls.log"
}

@test "setup_r adds the Rprofile line once and rewrites only its own Renviron lines" {
  local rhome="$BATS_TEST_TMPDIR/rhome"
  mkdir -p "$rhome/etc" "$BATS_TEST_TMPDIR/lib" "$H/.fnkc-library"
  : >"$BATS_TEST_TMPDIR/lib/Rprofile.R"
  fake_reply -o "$rhome" -- R RHOME
  fake_reply -o 1000 -- stat
  printf '%s\n' 'R_LIBS=/keep' 'RENV_PATHS_CACHE=/home/analyst/.fnkc-library/old' 'RENV_CONFIG_REPOS_OVERRIDE=old' \
    >"$rhome/etc/Renviron.site"
  FNKC_CRAN_MIRROR=https://m.example/CRAN/ run step setup_r setup_r
  assert_status 0
  [[ "$(grep -c 'fnkc/Rprofile.R\|lib/Rprofile.R' "$rhome/etc/Rprofile.site")" -eq 1 ]]
  [[ "$(cat "$rhome/etc/Renviron.site")" == "R_LIBS=/keep
RENV_PATHS_CACHE=$H/.fnkc-library/renv-cache
RENV_CONFIG_EXTERNAL_LIBRARIES=/usr/local/lib/R/site-library
RENV_CONFIG_REPOS_OVERRIDE=https://m.example/CRAN/" ]]
  refute_called chown
}

@test "setup_r surfaces a failing R" {
  fake_reply -s 2 -e 'R: boom' -- R RHOME
  run step setup_r
  assert_status 2
}

@test "write_identity replaces its own lines in /etc/environment" {
  printf '%s\n' 'PATH=/usr/bin' 'FNKC_PROJECT=old' 'FNKC_IMAGE_DIGEST=old' >"$BATS_TEST_TMPDIR/environment"
  FNKC_PROJECT=proj run step write_identity
  assert_status 0
  [[ "$(cat "$BATS_TEST_TMPDIR/environment")" == $'PATH=/usr/bin\nFNKC_IMAGE_DIGEST=unknown\nFNKC_PROJECT=proj' ]]
  FNKC_IMAGE_DIGEST="r-env@$HEX" run step write_identity
  assert_status 0
  [[ "$(cat "$BATS_TEST_TMPDIR/environment")" == "PATH=/usr/bin"$'\n'"FNKC_IMAGE_DIGEST=r-env@$HEX" ]]
}

@test "set_autosave runs Positron's node as analyst on the Machine settings; a failure is only a warning" {
  run step set_autosave
  assert_status 0
  refute_called runuser
  mkdir -p "$H/.positron-server/bin/abc" "$H/.positron-server/data"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$H/.positron-server/bin/abc/node"
  command -p chmod +x "$H/.positron-server/bin/abc/node"
  fake_reply -- runuser
  run step set_autosave
  assert_status 0
  assert_called runuser -u analyst -- mkdir -p -- "$H/.positron-server/data/Machine"
  grep -q "^runuser -u analyst -- $H/.positron-server/bin/abc/node -e .*settings.json\$" "$FAKE_DIR/calls.log"
  fake_reply -s 1 -- runuser
  run step set_autosave
  assert_status 0
  assert_output_contains 'could not set autosave'
}

@test "clear_run_state removes the previous run's marker, pid, keep, job leases and OOM marker, nothing else" {
  local r="$BATS_TEST_TMPDIR/run" t="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$r" "$t/fnkc-jobs"
  touch "$r/fnkc-ready" "$r/fnkc-sshd.pid" "$r/fnkc-keep" "$r/other" "$t/fnkc-jobs/123" "$t/.fnkc-oom-seen" "$t/other"
  TMP_DIR="$t" run step clear_run_state
  assert_status 0
  [[ ! -e "$r/fnkc-ready" && ! -e "$r/fnkc-sshd.pid" && ! -e "$r/fnkc-keep" ]]
  [[ ! -e "$t/fnkc-jobs" && ! -e "$t/.fnkc-oom-seen" ]]
  [[ -e "$r/other" && -e "$t/other" ]]
}

# main_bg: the entrypoint's main in the background, its paths in the test directory; the idle watch a no-op
main_bg() {
  R="$BATS_TEST_TMPDIR/run"
  mkdir -p "$R"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BATS_TEST_TMPDIR/idle-watch"
  command -p chmod +x "$BATS_TEST_TMPDIR/idle-watch"
  bash -c 'source "$1"; H="$2"; FNKC_LIB_DIR="$3/lib"; ETC_ENVIRONMENT="$3/environment"; RUN_DIR="$3/run"
    IDLE_WATCH="$3/idle-watch"; RESTORED_FLAG="$3/restored"; TMP_DIR="$3/tmp" main' \
    main "$E" "$H" "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/main.out" 2>&1 &
  MAIN=$!
}

@test "main runs no sshd, marks the container ready after the setup and ends cleanly on TERM" {
  fake_reply -- ssh-keygen
  fake_reply -o "$BATS_TEST_TMPDIR/rhome" -- R
  # A marker and an sshd pid left from the previous run go first
  mkdir -p "$BATS_TEST_TMPDIR/run"
  echo 1 >"$BATS_TEST_TMPDIR/run/fnkc-ready"
  echo 1 >"$BATS_TEST_TMPDIR/run/fnkc-sshd.pid"
  main_bg
  local i
  for ((i = 0; i < 100; i++)); do
    if [[ ! -e "$R/fnkc-sshd.pid" && -s "$R/fnkc-ready" && "$(cat "$R/fnkc-ready")" != 1 ]]; then break; fi
    command -p sleep 0.1
  done
  [[ "$(cat "$R/fnkc-ready")" =~ ^[0-9]+$ && "$(cat "$R/fnkc-ready")" != 1 ]]
  [[ ! -e "$R/fnkc-sshd.pid" && -d "$R/sshd" ]]
  assert_called ssh-keygen -A
  refute_called sshd
  kill -0 "$MAIN"
  kill -TERM "$MAIN"
  local status=0
  wait "$MAIN" || status=$?
  ((status == 0))
}

@test "main does not mark the container ready when the setup fails" {
  fake_reply -s 1 -e 'ssh-keygen: cannot write host keys' -- ssh-keygen
  fake_reply -o "$BATS_TEST_TMPDIR/rhome" -- R
  main_bg
  local status=0
  wait "$MAIN" || status=$?
  ((status != 0))
  [[ ! -e "$R/fnkc-ready" ]]
  grep -q 'cannot write host keys' "$BATS_TEST_TMPDIR/main.out"
}
