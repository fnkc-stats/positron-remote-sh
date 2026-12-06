#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats' run --separate-stderr
# server/admin/{add-user,remove-user,list-users}.sh, server/lib/users.sh and the `fnkc-ctl admin` dispatcher.
#
# The tests run as an ordinary user that is also the gateway account (getent is faked to say so), so every step the
# scripts do "as the account" runs as this user; as root they go through setpriv.

bats_require_minimum_version 1.5.0

KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyzgwIWV9ejTLZoo+ZZhtojfQhlG/O91bCQiNecT28P alice@laptop'
FP='SHA256:oZG1ZrZpgNiAOZ55NFw4Pjfue/eqI9SpSsboFu5NxBs'
KEY2='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOfakeKeyForTestsOnly new'
L='{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"a"}'

setup() {
  load '../helpers/common'
  setup_fakes getent logger
  export FNKC_LOG=stderr
  HOME_DIR="$BATS_TEST_TMPDIR/home"
  AUTH="$HOME_DIR/.ssh/authorized_keys"
  KEYS="$BATS_TEST_TMPDIR/keys"
  CONF="$BATS_TEST_TMPDIR/agent.json"
  mkdir -p -- "$HOME_DIR"
  jq -n --arg k "$KEYS" --arg l "$BATS_TEST_TMPDIR/locks" '{keysDir: $k, lockDir: $l}' >"$CONF"
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$HOME_DIR:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  local d
  d="$(fake_dir logger)"
  printf '#!/bin/bash\nprintf "%%s %%s %%s\\n" "$2" "$4" "$6" >>"$FAKE_DIR/journal"\n' >"$d/run"
  chmod +x -- "$d/run"
  : >"$FAKE_DIR/journal"
  export HOME_DIR AUTH KEYS CONF
}

# admin <command> [arg...]: the admin script, as the dispatcher runs it, with this test's account and config.
admin() {
  local sub="$1"
  shift
  bash "$REPO_ROOT/server/admin/$sub.sh" --account fnkcsh --agent-config "$CONF" "$@"
}

line_of() { printf 'command="/opt/fnkc-ctl-sh/fnkc-ctl serve --user %s",restrict %s %s fnkc-ctl-sh:%s\n' "$1" "$2" "$3" "$1"; }

cobj() { jq -cn --arg n "/$1" --argjson l "$2" --argjson r "$3" '{Name: $n, Config: {Labels: $l}, State: {Running: $r}}'; }

@test "add-user writes the key and the forced-command line, both private where they must be, and journals it" {
  SUDO_USER=admin1 run --separate-stderr admin add-user alice "$KEY"
  assert_status 0
  [ "$output" = "alice may now start containers here ($AUTH)" ]
  [[ "$stderr" != *"Replaced the existing public key"* ]]
  [ "$(cat "$KEYS/alice.pub")" = "$KEY" ]
  [ "$(cat "$AUTH")" = "$(line_of alice ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyzgwIWV9ejTLZoo+ZZhtojfQhlG/O91bCQiNecT28P)" ]
  [ "$(stat -c %a "$AUTH")" = 600 ]
  [ "$(stat -c %a "$HOME_DIR/.ssh")" = 700 ]
  [ "$(stat -c %a "$KEYS/alice.pub")" = 644 ]
  [ "$(stat -c %u "$AUTH")" = "$(id -u)" ]
  [ -z "$(find "$HOME_DIR/.ssh" "$KEYS" -name 'authorized_keys.*' -o -name '.*pub*')" ]
  run cat "$FAKE_DIR/journal"
  [[ "$output" == "fnkc-ctl-sh user.info user=alice command=admin-add-user by=admin1 key=$FP ms="*" result=ok ctl="* ]]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/locks")" = 700 ]
}

@test "add-user reads a key file, keeps other lines, and replaces the line of a user added again" {
  mkdir -p -- "$HOME_DIR/.ssh"
  printf '%s\n\n%s\n' 'ssh-rsa AAAAB3hand written-by-admin' "$(line_of bob ssh-ed25519 AAAAbob)" >"$AUTH"
  printf '%s\r\nssh-rsa AAAAsecondline\n' "$KEY" >"$BATS_TEST_TMPDIR/alice.pub"
  run admin add-user alice "$BATS_TEST_TMPDIR/alice.pub"
  assert_status 0
  [ "$(cat "$KEYS/alice.pub")" = "$KEY" ]
  run --separate-stderr admin add-user alice "$KEY2"
  assert_status 0
  [[ "$stderr" == *"Replaced the existing public key for alice"* ]]
  [ "$output" = "alice may now start containers here ($AUTH)" ]
  expected="ssh-rsa AAAAB3hand written-by-admin
$(line_of bob ssh-ed25519 AAAAbob)
$(line_of alice ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOfakeKeyForTestsOnly)"
  [ "$(cat "$AUTH")" = "$expected" ]
  [ "$(cat "$KEYS/alice.pub")" = "$KEY2" ]
  run admin list-users
  assert_status 0
  [ "$output" = $'bob\nalice' ]
}

@test "add-user refuses anything that is not one public key, and writes nothing" {
  local k
  for k in '' 'not a key' 'ssh-dss AAAAB3' "$KEY"$'\n'"$KEY2" 'command="id" ssh-ed25519 AAAAC3Nz' \
    'ssh-ed25519 AAAA"C3' 'ssh-ed25519 AAAA\C3' 'ssh-ed25519 AAAA,command="id"' "ssh-ed25519 AAAA x"$'\e'"[2J" \
    'restrict,ssh-ed25519 AAAAC3'; do
    run admin add-user alice "$k"
    assert_status 1
    assert_output_contains 'not an SSH public key'
  done
  [ ! -e "$AUTH" ] && [ ! -e "$KEYS" ]
  [ ! -s "$FAKE_DIR/journal" ]
}

@test "hostile user names are refused before anything is written" {
  local n
  for n in Alice 'a b' ../x 'a;id' 'al"ice' 'a$(id)' $'al\nice' 1alice a-b aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; do
    run admin add-user "$n" "$KEY"
    assert_status 1
    assert_output_contains 'invalid user name'
    run admin remove-user "$n" --lose-work
    assert_status 1
    assert_output_contains 'invalid user name'
  done
  run admin add-user -x "$KEY"
  assert_status 1
  assert_output_contains 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin add-user'
  [ ! -e "$AUTH" ] && [ ! -e "$KEYS" ]
  refute_called docker
}

@test "list-users: only marked lines with a valid user, and nothing when there is no file" {
  run admin list-users
  assert_status 0
  [ -z "$output" ]
  mkdir -p -- "$HOME_DIR/.ssh"
  printf '%s\n' "$(line_of alice t d)  " 'ssh-ed25519 AAAA x fnkc-ctl-sh:Bad' 'ssh-ed25519 AAAA fnkc-ctl:carol' \
    'ssh-ed25519 AAAA fnkc-ctl-sh:dave' >"$AUTH"
  run admin list-users
  [ "$output" = $'alice\ndave' ]
  run admin list-users extra
  assert_status 1
}

@test "an account that does not exist or is root is refused" {
  fake_reply -s 2 -- getent passwd -- nobody2
  run bash "$REPO_ROOT/server/admin/list-users.sh" --account nobody2 --agent-config "$CONF"
  assert_status 1
  assert_output_contains "no user account 'nobody2' on this machine"
  fake_reply -o 'toor:x:0:0::/root:/bin/sh' -- getent passwd -- toor
  run bash "$REPO_ROOT/server/admin/list-users.sh" --account toor --agent-config "$CONF"
  assert_status 1
  assert_output_contains 'must be an ordinary user'
  run bash "$REPO_ROOT/server/admin/list-users.sh" --account 'a;id' --agent-config "$CONF"
  assert_status 1
  assert_output_contains 'invalid account name'
}

@test "remove-user without --lose-work checks for projects first (test/server/offboard.bats); none: it revokes" {
  admin add-user alice "$KEY"
  : >"$FAKE_DIR/journal"
  fake_reply -o '' -- docker ps
  fake_reply -o '' -- docker volume ls -q
  run --separate-stderr admin remove-user alice
  assert_status 0
  [ "$output" = 'alice revoked; containers stopped, volumes kept for you to decide' ]
  [ -z "$stderr" ]
  [ ! -e "$KEYS/alice.pub" ] && [ ! -s "$AUTH" ]
  assert_called docker ps -a --format '{{.Names}}'
  assert_called docker volume ls -q
  run cat "$FAKE_DIR/journal"
  [[ "$output" == "fnkc-ctl-sh user.info user=alice command=admin-remove-user key=$FP ms="*" result=ok"* ]]
}

@test "remove-user --lose-work revokes, then stops only the user's own running projects" {
  admin add-user bob "$KEY2"
  admin add-user alice "$KEY"
  : >"$FAKE_DIR/journal"
  fake_reply -o $'id1\nid2\nid3' -- docker ps -aq --no-trunc
  jq -cn --argjson a "$(cobj fnkcsh-alice-a "$L" true)" \
    --argjson b "$(cobj fnkcsh-alice-b '{"fnkcsh.managed":"1","fnkcsh.user":"alice","fnkcsh.project":"b"}' false)" \
    --argjson c "$(cobj fnkcsh-bob-a "$L" true)" \
    '[$a, $b, $c]' >"$(fake_dir docker container inspect)/stdout"
  fake_reply -o "[$(cobj fnkcsh-alice-a "$L" true)]" -- docker container inspect -- fnkcsh-alice-a
  fake_reply -o fnkcsh-alice-a -- docker stop
  SUDO_USER=admin1 run --separate-stderr admin remove-user alice --lose-work
  assert_status 0
  [ "$output" = $'stopped: a\nalice revoked; containers stopped, volumes kept for you to decide' ]
  [[ "$stderr" == *"--lose-work: revoking without checking alice's projects"* ]]
  [ ! -e "$KEYS/alice.pub" ] && [ -f "$KEYS/bob.pub" ]
  [ "$(cat "$AUTH")" = "$(line_of bob ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOfakeKeyForTestsOnly)" ]
  assert_called docker stop --time 90 -- fnkcsh-alice-a
  [ "$(fake_calls docker | grep -c ' stop ')" = 1 ]
  run cat "$FAKE_DIR/journal"
  [[ "$output" == "fnkc-ctl-sh user.info user=alice command=admin-remove-user by=admin1 key=$FP lostWork=true stopped=a ms="*" result=ok"* ]]
}

@test "remove-user: a failed stop surfaces after the key is gone; a docker failure ends with a journal line" {
  admin add-user alice "$KEY"
  : >"$FAKE_DIR/journal"
  fake_reply -o id1 -- docker ps -aq --no-trunc
  fake_reply -o "[$(cobj fnkcsh-alice-a "$L" true)]" -- docker container inspect
  fake_reply -s 1 -e 'Error response from daemon: cannot stop container' -- docker stop
  run admin remove-user alice --lose-work
  assert_status 1
  assert_output_contains 'could not stop a: docker stop: Error response from daemon: cannot stop container'
  assert_output_contains 'alice is revoked, but 1 container(s) still run'
  [ ! -e "$KEYS/alice.pub" ] && [ ! -s "$AUTH" ]
  grep -q 'result=error' "$FAKE_DIR/journal"

  admin add-user alice "$KEY"
  : >"$FAKE_DIR/journal"
  fake_reply -s 1 -e 'Cannot connect to the Docker daemon' -- docker ps -aq --no-trunc
  run admin remove-user alice --lose-work
  assert_status 1
  assert_output_contains 'Cannot connect to the Docker daemon'
  [ ! -e "$KEYS/alice.pub" ]
  grep -q 'user.warning user=alice command=admin-remove-user .*result=error error="failed (exit status 1)"' "$FAKE_DIR/journal"
}

# keys_stat: config_check_keys_dir's stat says root-owned 755 for every directory, $KEYS_STAT for $KEYS_STAT_PATH;
# every other stat (the lock directory) is the real one. The root-only keysDir check runs as this user too.
keys_stat() {
  setup_fakes getent logger stat
  local d
  d="$(fake_dir stat)"
  cat >"$d/run" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2 $3" != '-c %u:%a --' ]]; then exec /usr/bin/stat "$@"; fi
if [[ "$4" == "${KEYS_STAT_PATH-}" ]]; then printf '%s\n' "$KEYS_STAT"; else printf '%s\n' 0:755; fi
EOF
  chmod +x -- "$d/run"
  export FNKC_USERS_TEST_KEYS_CHECK=1
}

@test "remove-user with an unsafe keysDir removes the line and stops projects, keeps the key file, and fails" {
  admin add-user alice "$KEY"
  keys_stat
  : >"$FAKE_DIR/journal"
  fake_reply -o id1 -- docker ps -aq --no-trunc
  fake_reply -o "[$(cobj fnkcsh-alice-a "$L" true)]" -- docker container inspect
  fake_reply -o fnkcsh-alice-a -- docker stop
  KEYS_STAT_PATH="$KEYS" KEYS_STAT=999:755 run --separate-stderr admin remove-user alice --lose-work
  assert_status 1
  [[ "$stderr" == *"keysDir: $KEYS must be root-owned and not writable by group or others; $KEYS/alice.pub will not be read or removed"* ]]
  [[ "$stderr" == *"alice's authorized_keys line is removed and the running projects are stopped, but $KEYS/alice.pub is not"* ]]
  [ ! -s "$AUTH" ] && [ -f "$KEYS/alice.pub" ]
  assert_called docker stop --time 90 -- fnkcsh-alice-a
  run cat "$FAKE_DIR/journal"
  [[ "$output" == *"command=admin-remove-user keysDir=unsafe lostWork=true stopped=a "*"result=error"* ]]
  [[ "$output" != *key=* ]]

  # Once keysDir is fixed, a second run finishes the revocation; the key file still asks for the project check.
  : >"$FAKE_DIR/journal"
  fake_reply -o '' -- docker ps
  fake_reply -o '' -- docker ps -aq --no-trunc
  fake_reply -o '' -- docker volume ls -q
  KEYS_STAT_PATH="$KEYS" KEYS_STAT=0:755 run --separate-stderr admin remove-user alice
  assert_status 0
  [ ! -e "$KEYS/alice.pub" ]
  assert_called docker volume ls -q
  grep -q "key=$FP .*result=ok" "$FAKE_DIR/journal"
}

@test "remove-user never reads or removes through a symlinked keysDir, and still checks the projects first" {
  admin add-user alice "$KEY"
  mv -- "$KEYS" "$BATS_TEST_TMPDIR/real-keys"
  ln -s -- "$BATS_TEST_TMPDIR/real-keys" "$KEYS"
  keys_stat
  : >"$FAKE_DIR/journal"
  fake_reply -o '' -- docker ps
  fake_reply -o '' -- docker ps -aq --no-trunc
  fake_reply -o '' -- docker volume ls -q
  run --separate-stderr admin remove-user alice
  assert_status 1
  [[ "$stderr" == *"keysDir: $KEYS must be a directory without a symbolic link"* ]]
  [ ! -s "$AUTH" ] && [ -f "$BATS_TEST_TMPDIR/real-keys/alice.pub" ]
  assert_called docker volume ls -q
  run cat "$FAKE_DIR/journal"
  [[ "$output" == *"keysDir=unsafe"*"result=error"* && "$output" != *key=* ]]
}

@test "add-user replaces a symlinked authorized_keys instead of writing through it" {
  mkdir -p -- "$HOME_DIR/.ssh"
  printf 'secret\n' >"$BATS_TEST_TMPDIR/elsewhere"
  ln -s -- "$BATS_TEST_TMPDIR/elsewhere" "$AUTH"
  run admin add-user alice "$KEY"
  assert_status 0
  [ ! -L "$AUTH" ]
  [ "$(cat "$BATS_TEST_TMPDIR/elsewhere")" = secret ]
}

@test "fnkc-ctl admin: missing command files, unknown words and root are clear errors" {
  run "$REPO_ROOT/server/fnkc-ctl" admin nosuch
  assert_status 1
  assert_output_contains 'admin nosuch: no such command in this release'
  run "$REPO_ROOT/server/fnkc-ctl" admin '../serve'
  assert_status 1
  assert_output_contains 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin <command>'
  run "$REPO_ROOT/server/fnkc-ctl" admin
  assert_status 1
  assert_output_contains 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin <command>'
  if ((EUID != 0)); then
    run "$REPO_ROOT/server/fnkc-ctl" admin list-users
    assert_status 1
    assert_output_contains 'admin commands require root: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin list-users'
  fi
  printf '{"keysDir":"/k"}\n' >"$BATS_TEST_TMPDIR/empty.json"
  run --separate-stderr "$REPO_ROOT/server/fnkc-ctl" admin check-config --account nobody "$BATS_TEST_TMPDIR/empty.json"
  assert_status 0
  [ "$(jq -r '.limits.memory' <<<"$output")" = 4g ]
}
