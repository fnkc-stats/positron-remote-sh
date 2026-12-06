#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats' run --separate-stderr
# server/install.sh: releases with a MANIFEST, the current/previous-release switch, rollback, recovery of an
# interrupted switch, dependency checks, /etc/fnkc-ctl-sh, the trust root and its weekly timer, the account and the sshd
# drop-in.
#
# Every path is under FNKC_INSTALL_TEST_ROOT; root-only commands (id, chown, useradd, usermod, getent, setpriv, sshd)
# are fakes. The fake setpriv runs the command as this user, except the program itself (its check-config needs the
# real host), which it only records.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  local uid gid
  uid="$(id -u)"
  gid="$(id -g)"
  setup_fakes id chown useradd usermod getent setpriv sshd logger journalctl systemctl restic
  export FNKC_INSTALL_TEST_ROOT="$BATS_TEST_TMPDIR/root"
  R="$FNKC_INSTALL_TEST_ROOT"
  P="$R/opt/fnkc-ctl-sh"
  E="$R/etc/fnkc-ctl-sh"
  ACCOUNT_HOME="$BATS_TEST_TMPDIR/home"
  BUNDLE="$BATS_TEST_TMPDIR/bundle"
  mkdir -p -- "$R/etc/ssh" "$ACCOUNT_HOME" "$BUNDLE"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' >"$R/etc/ssh/sshd_config"
  cp -R -- "$REPO_ROOT/server" "$REPO_ROOT/container" "$BUNDLE/"
  fake_reply -o 0 -- id -u
  fake_reply -- chown
  fake_reply -- usermod
  fake_reply -- useradd
  fake_reply -- logger
  fake_reply -- docker info
  fake_reply -o 'restic 0.17.0 compiled with go1.23.1 on linux/amd64' -- restic version
  fake_reply -o 'docker:x:999:' -- getent group docker
  fake_reply -o "fnkcsh:x:$uid:$gid::$ACCOUNT_HOME:/bin/sh" -- getent passwd -- fnkcsh
  fake_reply -- sshd -t
  fake_reply -o $'disableforwarding yes\npermituserenvironment no\nacceptenv LANG LC_*' -- sshd -T
  local d
  d="$(fake_dir setpriv)"
  cat >"$d/run" <<'EOF'
#!/usr/bin/env bash
while (($#)) && [[ "$1" != -- ]]; do shift; done
shift
case "$1" in
  */fnkc-ctl)
    printf '%s\n' "$*" >>"$FAKE_DIR/program.log"
    [[ "${CHECK_STATUS:-0}" == 0 ]] || exit "$CHECK_STATUS"
    jq --arg default "$ACCOUNT_HOME/.cache/fnkc-ctl/locks" '.lockDir //= $default' "${@: -1}"
    exit
    ;;
esac
exec "$@"
EOF
  chmod +x -- "$d/run"
  # The journal holds what the fake logger was given
  d="$(fake_dir journalctl)"
  printf '#!/bin/sh\ncat -- "$FAKE_DIR/calls.log"\n' >"$d/run"
  chmod +x -- "$d/run"
  export R P E ACCOUNT_HOME BUNDLE
}

# shellcheck disable=SC2120 # called through bats run with arguments
install_sh() { bash "$BUNDLE/server/install.sh" "$@"; }
installed() { bash "$P/install.sh" "$@"; }
link() { readlink -- "$P/$1"; }
bump() { printf '%s\n' "$1" >"$BUNDLE/server/VERSION"; }

@test "a fresh install stages a complete release, switches current and sets up /etc, the account and sshd" {
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  cur="$(link current)"
  [[ "$cur" =~ ^releases/0\.1\.0-dev-[0-9a-f]{12}$ ]]
  refute test -e "$P/previous-release"
  (cd "$P/$cur" && sha256sum --quiet --strict -c MANIFEST)
  grep -qx '[0-9a-f]\{64\}  server/fnkc-ctl' "$P/$cur/MANIFEST"
  grep -qx '[0-9a-f]\{64\}  container/entrypoint.sh' "$P/$cur/MANIFEST"
  [ -x "$P/$cur/server/fnkc-ctl" ]
  [ "$(stat -c %a "$P/$cur/server/lib/core.sh")" = 644 ]
  [ "$(cat "$P/fnkc-ctl")" = "$(printf '#!/bin/bash -p\nexec %s/current/server/fnkc-ctl "$@"' "$P")" ]
  [ -x "$P/fnkc-ctl" ]
  [ ! -L "$P/fnkc-ctl" ]
  cmp -- "$BUNDLE/server/install.sh" "$P/install.sh"
  [ "$(stat -c %a "$E/keys")" = 755 ]
  assert_called chown root:root -- "$E/keys"
  assert_called chown root:root -- "$E"
  cmp -- "$BUNDLE/server/agent.example.json" "$E/agent.json"
  [ "$(jq -e .idleMinutes "$E/agent.json")" = 120 ]
  [ "$(stat -c %a "$E/agent.json")" = 644 ]
  [[ "$stderr" == *"trusted-root.jsonl is missing"* ]]
  refute_called useradd
  assert_called usermod -a -G docker -- fnkcsh
  [ "$(stat -c %a "$ACCOUNT_HOME/.ssh")" = 700 ]
  [ "$(stat -c '%u:%a' -- "$ACCOUNT_HOME/.cache/fnkc-ctl/locks")" = "$(stat -c %u -- "$ACCOUNT_HOME"):700" ]
  [[ "$stderr" != *"restic"* ]]
  grep -qx 'Match User fnkcsh' "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  grep -qx '    DisableForwarding yes' "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  assert_called sshd -t
  grep -qxF -- "$P/fnkc-ctl admin check-config --account fnkcsh $E/agent.json" "$FAKE_DIR/program.log"
  assert_called logger -t fnkc-ctl-sh -p user.info -- "command=install release=${cur#releases/}"
  [[ "$output" == *"Done: fnkc-ctl 0.1.0-dev"* ]]
}

@test "lockDir: install creates the configured path as the account and rejects loose permissions before switching" {
  custom="$ACCOUNT_HOME/custom locks"
  mkdir -p -- "$E"
  jq --arg lockDir "$custom" '.lockDir = $lockDir' "$BUNDLE/server/agent.example.json" >"$E/agent.json"
  install_sh
  [ "$(stat -c '%u:%a' -- "$custom")" = "$(stat -c %u -- "$ACCOUNT_HOME"):700" ]
  first="$(link current)"
  touch -- "$custom/host.kernel"
  chmod 0755 -- "$custom"
  bump 0.2.0
  run --separate-stderr install_sh
  assert_status 1
  [[ "$stderr" == *"lockDir"*"$custom"*"mode 700"*"nothing switched"* ]]
  [ "$(link current)" = "$first" ]
  test -f "$custom/host.kernel"
  [ "$(stat -c %a -- "$custom")" = 755 ]
}

@test "lockDir: a directory owned by a different account prevents installation" {
  mkdir -p -- "$ACCOUNT_HOME/.cache/fnkc-ctl"
  mkdir -m 0700 -- "$ACCOUNT_HOME/.cache/fnkc-ctl/locks"
  wrong_uid=1
  [[ "$(stat -c %u -- "$ACCOUNT_HOME")" != 1 ]] || wrong_uid=2
  fake_reply -o "fnkcsh:x:$wrong_uid:12345::$ACCOUNT_HOME:/bin/sh" -- getent passwd -- fnkcsh
  run --separate-stderr install_sh
  assert_status 1
  [[ "$stderr" == *"owned by fnkcsh"*"nothing switched"* ]]
  refute test -e "$P/current"
}

@test "an older restic warns without preventing installation" {
  fake_reply -o 'restic 0.9.9 compiled with go1.18 on linux/amd64' -- restic version
  run --separate-stderr install_sh
  assert_status 0
  [[ "$stderr" == *"restic 0.17 or newer"*"volume backups"* ]]
  test -x "$P/current/server/fnkc-ctl"
}

@test "journal failures warn without turning a successful install into a failure" {
  fake_reply -s 1 -- logger
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"could not journal install"* ]]
  [ -x "$P/current/server/fnkc-ctl" ]
}

@test "the example agent.json passes check-config" {
  run --separate-stderr bash "$REPO_ROOT/server/admin/check-config.sh" --account fnkcsh "$REPO_ROOT/server/agent.example.json"
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  [ "$(jq -r .keysDir <<<"$output")" = /etc/fnkc-ctl-sh/keys ]
}

@test "the account is created when it is missing" {
  fake_reply -n 1 -s 2 -- getent passwd -- fnkcsh
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  assert_called useradd --system --create-home --shell /bin/sh -- fnkcsh
}

@test "an upgrade keeps the replaced release as previous; a third prunes the oldest; the same bundle switches nothing" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  [ "$second" != "$first" ]
  [[ "$second" == releases/0.2.0-* ]]
  [ "$(link previous-release)" = "$first" ]
  bump 0.3.0
  install_sh
  [ "$(link previous-release)" = "$second" ]
  refute test -e "$P/$first"
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2 ]
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$output" == *"is installed already"* ]]
  [ "$(link previous-release)" = "$second" ]
}

@test "a changed file makes a new release even with the same version" {
  install_sh
  first="$(link current)"
  printf '# changed\n' >>"$BUNDLE/server/lib/core.sh"
  install_sh
  [ "$(link current)" != "$first" ]
  [ "$(link previous-release)" = "$first" ]
}

@test "--rollback swaps current and previous-release, and again rolls forward" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"Rolled back: fnkc-ctl 0.1.0-dev is active"* ]]
  [ "$(link current)" = "$first" ]
  [ "$(link previous-release)" = "$second" ]
  assert_called logger -t fnkc-ctl-sh -p user.info -- "command=rollback release=${first#releases/} previous=${second#releases/}"
  installed --rollback --yes
  [ "$(link current)" = "$second" ]
  [ "$(link previous-release)" = "$first" ]
  assert_called logger -t fnkc-ctl-sh -p user.info -- "command=rollback release=${second#releases/} previous=${first#releases/}"
}

@test "--rollback refuses without confirmation, without a previous release, or when it is damaged" {
  install_sh
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"there is no previous release"* ]]
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  run --separate-stderr installed --rollback </dev/null
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"confirmation needed"* ]]
  printf 'tampered\n' >>"$P/$first/server/lib/serve.sh"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"is incomplete or its files changed"* ]]
  [ "$(link current)" = "$second" ]
  [ "$(link previous-release)" = "$first" ]
  # An extra file is as bad as a changed one
  sed -i '$d' "$P/$first/server/lib/serve.sh"
  touch "$P/$first/server/requests/planted.sh"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 1 ]
  [ "$(link current)" = "$second" ]
}

@test "the installed copy only rolls back" {
  install_sh
  run --separate-stderr installed
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"here it only rolls back"* ]]
}

@test "an interrupted switch is completed by the next run" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  # Stopped after previous-release was set, before current: as a rollback to first would leave it
  ln -sfn -- "$second" "$P/previous-release"
  ln -sfn -- "$second" "$P/current"
  printf '%s\n' "$first" "$second" "$second" "$first" >"$P/.release-switch"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"Completed an interrupted switch of releases: ${first#releases/} is active"* ]]
  [ "$(link current)" = "$first" ]
  [ "$(link previous-release)" = "$second" ]
  refute test -e "$P/.release-switch"
  assert_called logger -t fnkc-ctl-sh -p user.info -- "command=switch-recovery outcome=completed release=${first#releases/}"
}

@test "an interrupted switch to a damaged release is undone" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  ln -sfn -- "$second" "$P/previous-release"
  printf '%s\n' "$first" "$second" "$second" "$first" >"$P/.release-switch"
  printf 'x\n' >>"$P/$first/server/VERSION"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"Undid an interrupted switch"* ]]
  [ "$(link current)" = "$second" ]
  [ "$(link previous-release)" = "$first" ]
  assert_called logger -t fnkc-ctl-sh -p user.info -- "command=switch-recovery outcome=undone release=${second#releases/}"
}

@test "a switch record that matches neither state is dropped with a warning" {
  install_sh
  bump 0.2.0
  install_sh
  printf '%s\n' releases/x releases/y releases/z releases/w >"$P/.release-switch"
  cur="$(link current)"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"does not match current and previous-release"* ]]
  [ "$(link previous-release)" = "$cur" ]
  refute test -e "$P/.release-switch"
}

@test "refuses: not root, unknown option, account option, another installer running" {
  fake_reply -o 1000 -- id -u
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"run as root"* ]]
  fake_reply -o 0 -- id -u
  run --separate-stderr install_sh --force
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unknown option"* ]]
  run --separate-stderr install_sh --account fnkcsh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"--account was removed; the gateway account is fnkcsh"* ]]
  refute test -e "$P/current"
  mkdir -p -- "$P"
  exec 8>"$P/.install.lock"
  flock 8
  run --separate-stderr install_sh
  exec 8>&-
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"another install.sh is running"* ]]
  refute test -e "$P/current"
}

@test "an upgrade refuses an earlier custom gateway account before staging or replacing the SSH policy" {
  install_sh
  cur="$(link current)"
  dropin="$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  sed -i 's/fnkcsh/custom-gateway/g' "$dropin"
  before="$(cat -- "$dropin")"
  : >"$FAKE_DIR/calls.log"
  bump 0.2.0
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"uses a gateway account other than fnkcsh"* ]]
  [ "$(link current)" = "$cur" ]
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]
  [ "$(cat -- "$dropin")" = "$before" ]
  refute_called useradd
  refute_called usermod
  refute_called logger
}

# missing <command> <message>: without that command the install stops before anything is staged.
# CI uses the Linux test image, which must keep both dependencies absent.
missing() {
  rm -- "$FAKE_BIN/$1"
  if command -v "$1" >/dev/null; then
    if [[ "${CI:-}" == true ]]; then
      echo "$1 must be absent in the CI test image" >&2
      return 1
    fi
    skip "$1 is installed on this machine"
  fi
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"$2"* ]]
  refute test -e "$P/current"
  [ -z "$(ls -A "$P/releases")" ]
}

@test "a missing gh stops the install before anything is staged" {
  missing gh "GitHub CLI is required"
}

@test "a missing sshd stops the install before anything is staged" {
  missing sshd "OpenSSH server"
}

@test "missing gzip stops the install before any release is staged" {
  bin="$BATS_TEST_TMPDIR/bin-without-gzip"
  mkdir -- "$bin"
  for c in bash cat chmod chown dirname flock getent id install jq rm setpriv sha256sum timeout wc; do
    ln -s -- "$(command -v "$c")" "$bin/$c"
  done
  run --separate-stderr env PATH="$bin" bash "$BUNDLE/server/install.sh"
  assert_status 1
  [[ "$stderr" == *"gzip is required"* ]]
  refute test -e "$P/current"
  [ -z "$(ls -A "$P/releases")" ]
}

@test "Docker not running, no docker group, or a non-GNU tar stop the install" {
  fake_reply -s 1 -- docker info
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"Docker is not running"* ]]
  fake_reply -s 0 -- docker info
  fake_reply -s 2 -- getent group docker
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no docker group"* ]]
  fake_reply -o 'docker:x:999:' -s 0 -- getent group docker
  printf '#!/bin/sh\necho "bsdtar 3.7.2"\n' >"$FAKE_BIN/tar"
  chmod +x -- "$FAKE_BIN/tar"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"GNU tar is required"* ]]
  refute test -e "$P/current"
}

@test "default-address-pools unset, empty or unreadable in daemon.json warns; set, it does not; the install goes on" {
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"default-address-pools is not set in $R/etc/docker/daemon.json"* ]]
  mkdir -p -- "$R/etc/docker"
  for bad in '{"default-address-pools": []}' '{"log-driver": "local"}' 'not json'; do
    printf '%s\n' "$bad" >"$R/etc/docker/daemon.json"
    run --separate-stderr install_sh
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"default-address-pools is not set"* ]]
  done
  printf '%s\n' '{"default-address-pools": [{"base": "10.200.0.0/16", "size": 24}]}' >"$R/etc/docker/daemon.json"
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"default-address-pools"* ]]
}

@test "a bundle with a link or an odd file name is refused and nothing changes" {
  ln -s /etc/passwd "$BUNDLE/server/lib/evil.sh"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"link or special file"* ]]
  rm -- "$BUNDLE/server/lib/evil.sh"
  touch "$BUNDLE/server/lib/a b.sh"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unexpected name"* ]]
  refute test -e "$P/current"
  [ -z "$(ls -A "$P/releases")" ]
}

@test "an existing agent.json is kept; a linked one is refused" {
  mkdir -p -- "$E"
  printf '{"idleMinutes": 30}\n' >"$E/agent.json"
  install_sh
  [ "$(cat "$E/agent.json")" = '{"idleMinutes": 30}' ]
  rm -- "$E/agent.json"
  ln -s /etc/passwd "$E/agent.json"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"agent.json is a symbolic link"* ]]
}

@test "sshd -t failing puts the previous drop-in back, and nothing switches" {
  mkdir -p -- "$R/etc/ssh/sshd_config.d"
  printf 'old\n' >"$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  fake_reply -s 255 -e 'bad config' -- sshd -t
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"sshd configuration validation failed (sshd -t); the previous sshd drop-in is back and nothing switched"* ]]
  [[ "$stderr" != *"--rollback"* ]]
  [ "$(cat "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf")" = old ]
  refute test -e "$P/current"
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 0 ]
  rm -- "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  refute test -e "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  [ -z "$(find "$R/etc/ssh/sshd_config.d" -name '*.prev.*')" ]
}

@test "an sshd policy that allows forwarding or extra environment fails the install" {
  printf 'Port 22\n' >"$R/etc/ssh/sshd_config"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"must include /etc/ssh/sshd_config.d"* ]]
  printf 'Include /etc/ssh/sshd_config.d/*.conf\n' >"$R/etc/ssh/sshd_config"
  fake_reply -o $'disableforwarding no\npermituserenvironment no' -- sshd -T
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"does not disable forwarding"* ]]
  fake_reply -o $'disableforwarding yes\npermituserenvironment no\nacceptenv LANG PATH' -- sshd -T
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"AcceptEnv may only allow"*"nothing switched"* ]]
  # Each refusal removed the new drop-in (there was none before) and switched nothing
  refute test -e "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  refute test -e "$P/current"
}

@test "an upgrade whose sshd policy is refused keeps the old release and the old drop-in" {
  install_sh
  first="$(link current)"
  printf '# old\n' >"$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  bump 0.2.0
  fake_reply -o $'disableforwarding no\npermituserenvironment no' -- sshd -T
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"does not disable forwarding"*"nothing switched"* ]]
  [ "$(link current)" = "$first" ]
  [ "$(cat "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf")" = '# old' ]
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]
}

@test "the account failing Docker or check-config fails the install before anything switches" {
  fake_reply -s 1 -n 2 -- docker info
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"fnkcsh cannot use Docker"* ]]
  refute test -e "$P/current"
  export CHECK_STATUS=1
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"refuses $E/agent.json; nothing switched"* ]]
  [[ "$stderr" == *"Warning: removed the release 0.1.0-dev-"*", which failed before the switch"* ]]
  refute test -e "$P/current"
  # The refused candidate is not left in releases/
  [ -z "$(find "$P/releases" -mindepth 1 -maxdepth 1 -print -quit)" ]
  # The staged release is checked by its own path, as the account
  grep -qE -- "^$P/releases/0\.1\.0-dev-[0-9a-f]{12}/server/fnkc-ctl admin check-config --account fnkcsh $E/agent.json\$" \
    "$FAKE_DIR/program.log"
}

# ping_active: the installed program answers `agent ping` as user alice; prints its version
ping_active() {
  load '../helpers/gateway'
  setup_gateway
  run --separate-stderr env -i SSH_ORIGINAL_COMMAND='agent ping' SSH_CONNECTION='203.0.113.5 50022 198.51.100.7 22' \
    "$P/fnkc-ctl" serve --user alice --agent-config "$GW_CONFIG" --path "$GW_PATH"
  [ "$status" -eq 0 ]
  jq -er .result.version <<<"$output"
}

@test "an upgrade whose check fails leaves current, previous-release and both releases, and the old program answers" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  bump 0.3.0
  # The candidate refuses the settings
  export CHECK_STATUS=1
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"fnkc-ctl 0.3.0 refuses $E/agent.json; nothing switched"* ]]
  [[ "$stderr" != *"--rollback"* ]]
  [ "$(link current)" = "$second" ]
  [ "$(link previous-release)" = "$first" ]
  test -d "$P/$first"
  test -d "$P/$second"
  cmp -- "$P/$second/server/install.sh" "$P/install.sh"
  # The account cannot use Docker: each run above called docker info twice (as root, then as the account)
  unset CHECK_STATUS
  fake_reply -s 1 -n 8 -- docker info
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"cannot use Docker"*"nothing switched"* ]]
  [ "$(link current)" = "$second" ]
  [ "$(link previous-release)" = "$first" ]
  [ "$(ping_active)" = 0.2.0 ]
  # Neither failed 0.3.0 candidate stays in releases/
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2 ]
}

@test "a failed check removes the candidate, but never the release current or previous-release names" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  export CHECK_STATUS=1
  # The same bundle again: the candidate is current
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" != *"removed the release"* ]]
  test -d "$P/$second"
  # The previous release's bundle again: the candidate is previous-release
  bump 0.1.0-dev
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" != *"removed the release"* ]]
  [ "$(link current)" = "$second" ]
  [ "$(link previous-release)" = "$first" ]
  test -d "$P/$first"
  test -f "$P/$first/MANIFEST"
  # A new candidate is removed; the two linked releases stay
  bump 0.3.0
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"removed the release 0.3.0-"* ]]
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2 ]
  test -d "$P/$first"
  test -d "$P/$second"
}

@test "a failure after the switch prints the rollback command and prunes nothing" {
  install_sh
  first="$(link current)"
  bump 0.2.0
  install_sh
  second="$(link current)"
  bump 0.3.0
  # The trust root units cannot be written: a step after the switch
  mkdir -p -- "$R/run/systemd/system" "$R/etc/systemd"
  ln -s -- "$BATS_TEST_TMPDIR" "$R/etc/systemd/system"
  fake_reply -- systemctl
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"stopped after switching to fnkc-ctl 0.3.0"*"go back to fnkc-ctl 0.2.0: sudo $P/install.sh --rollback"* ]]
  [[ "$(link current)" == releases/0.3.0-* ]]
  [ "$(link previous-release)" = "$second" ]
  test -d "$P/$first"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 0 ]
  [ "$(link current)" = "$second" ]
  [ "$(ping_active)" = 0.2.0 ]
}

@test "programs are installed with mode 755 whatever the bundle says; a reinstall repairs a release with other modes" {
  chmod 0644 -- "$BUNDLE/server/fnkc-ctl" "$BUNDLE/server/refresh-trust-root.sh"
  install_sh
  cur="$(link current)"
  [ "$(stat -c %a "$P/$cur/server/fnkc-ctl")" = 755 ]
  [ "$(stat -c %a "$P/$cur/server/refresh-trust-root.sh")" = 755 ]
  [ "$(stat -c %a "$P/$cur/server/install.sh")" = 755 ]
  chmod 0644 -- "$P/$cur/server/fnkc-ctl"
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [ "$(link current)" = "$cur" ]
  [ "$(stat -c %a "$P/$cur/server/fnkc-ctl")" = 755 ]
  chmod 0666 -- "$P/$cur/server/lib/core.sh"
  install_sh
  [ "$(stat -c %a "$P/$cur/server/lib/core.sh")" = 644 ]
  # --rollback refuses a previous release whose program is not executable
  bump 0.2.0
  install_sh
  chmod 0644 -- "$P/$cur/server/fnkc-ctl"
  run --separate-stderr installed --rollback --yes
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"is incomplete or its files changed"* ]]
}

@test "an sshd_config without the Include stops the install before anything is staged" {
  printf 'Port 22\n' >"$R/etc/ssh/sshd_config"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"must include /etc/ssh/sshd_config.d"* ]]
  refute test -e "$P/current"
  [ -z "$(ls -A "$P/releases")" ]
}

# A trust root as refresh-trust-root.sh accepts it
TRUST='{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","tlogs":[{"baseUrl":"https://rekor.sigstore.dev"}]}'

@test "the trust root is downloaded with gh and installed with mode 644" {
  fake_reply -o "$TRUST" -- gh attestation trusted-root
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  assert_called gh attestation trusted-root
  [ "$(cat "$E/trusted-root.jsonl")" = "$TRUST" ]
  [ "$(stat -c %a "$E/trusted-root.jsonl")" = 644 ]
  [[ "$stderr" != *"trusted-root.jsonl is missing"* ]]
  [ -z "$(find "$E" -name 'trusted-root.jsonl.*')" ]
}

@test "no access to GitHub: the install succeeds with a warning that names FNKC_TRUSTED_ROOT" {
  fake_reply -s 1 -e 'error connecting to tuf-repo-cdn.sigstore.dev' -- gh attestation trusted-root
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  refute test -e "$E/trusted-root.jsonl"
  [[ "$stderr" == *"trusted-root.jsonl is missing"* ]]
  [[ "$stderr" == *"FNKC_TRUSTED_ROOT=trusted-root.jsonl"* ]]
  [[ "$output" == *"Done: fnkc-ctl"* ]]
}

@test "a failed or bogus download keeps the installed trust root" {
  mkdir -p -- "$E"
  printf '%s\n' "$TRUST" >"$E/trusted-root.jsonl"
  fake_reply -s 1 -- gh attestation trusted-root
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"keeping the installed one, last refreshed"* ]]
  [ "$(cat "$E/trusted-root.jsonl")" = "$TRUST" ]
  fake_reply -s 0 -o '<html>captive portal</html>' -- gh attestation trusted-root
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"keeping the installed one"* ]]
  [ "$(cat "$E/trusted-root.jsonl")" = "$TRUST" ]
}

@test "FNKC_TRUSTED_ROOT installs that file without gh" {
  printf '%s\n' "$TRUST" >"$BATS_TEST_TMPDIR/root.jsonl"
  FNKC_TRUSTED_ROOT="$BATS_TEST_TMPDIR/root.jsonl" run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  refute_called gh
  cmp -- "$BATS_TEST_TMPDIR/root.jsonl" "$E/trusted-root.jsonl"
  [ "$(stat -c %a "$E/trusted-root.jsonl")" = 644 ]
}

@test "a missing or bogus FNKC_TRUSTED_ROOT stops the install before anything changes" {
  FNKC_TRUSTED_ROOT="$BATS_TEST_TMPDIR/none.jsonl" run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"FNKC_TRUSTED_ROOT: no such file"* ]]
  printf '{"tlogs":[]}\n' >"$BATS_TEST_TMPDIR/bad.jsonl"
  FNKC_TRUSTED_ROOT="$BATS_TEST_TMPDIR/bad.jsonl" run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"is not a trust root"* ]]
  refute test -e "$P/current"
  [ -z "$(ls -A "$P/releases")" ]
  refute test -e "$E"
}

@test "a linked trust root is refused" {
  mkdir -p -- "$E"
  ln -s /etc/passwd "$E/trusted-root.jsonl"
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"trusted-root.jsonl is a symbolic link"* ]]
  refute_called gh
}

@test "with systemd: the hardened weekly service and timer are written and enabled" {
  mkdir -p -- "$R/run/systemd/system"
  fake_reply -- systemctl
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  u="$R/etc/systemd/system/fnkc-ctl-sh-trust-root"
  grep -qx 'ExecStart=/opt/fnkc-ctl-sh/current/server/refresh-trust-root.sh /etc/fnkc-ctl-sh/trusted-root.jsonl' "$u.service"
  grep -qx 'ReadWritePaths=/etc/fnkc-ctl-sh' "$u.service"
  grep -qx 'ProtectSystem=strict' "$u.service"
  grep -qx 'CapabilityBoundingSet=' "$u.service"
  grep -qx 'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6' "$u.service"
  grep -qx 'OnCalendar=weekly' "$u.timer"
  grep -qx 'Persistent=true' "$u.timer"
  [ "$(stat -c %a "$u.service")" = 644 ]
  [ "$(stat -c %a "$u.timer")" = 644 ]
  refute grep -qF -- "$R" "$u.service"
  assert_called systemctl daemon-reload
  assert_called systemctl enable --now fnkc-ctl-sh-trust-root.timer
  assert_called systemctl reload ssh.service
  [[ "$stderr" != *"no systemd"* ]]
}

@test "with systemd: SSH reload falls back to sshd.service" {
  mkdir -p -- "$R/run/systemd/system"
  fake_reply -- systemctl
  fake_reply -s 1 -- systemctl reload ssh.service
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  assert_called systemctl reload ssh.service
  assert_called systemctl reload sshd.service
}

@test "with systemd: failure to reload either SSH unit stops the install before the switch" {
  mkdir -p -- "$R/run/systemd/system"
  fake_reply -- systemctl
  fake_reply -s 1 -- systemctl reload
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  assert_called systemctl reload ssh.service
  assert_called systemctl reload sshd.service
  [[ "$stderr" == *"could not reload sshd; the previous sshd drop-in is back and nothing switched"* ]]
  # The reload with the drop-in removed again failed too: the admin is told to reload by hand
  [ "$(fake_calls systemctl | grep -c '^systemctl reload ssh.service$')" -eq 2 ]
  [[ "$stderr" == *"could not reload sshd with the previous drop-in either"* ]]
  refute test -e "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  refute test -e "$P/current"
  refute grep -Fxq -- 'systemctl daemon-reload' "$FAKE_DIR/calls.log"
}

@test "with systemd: an upgrade whose sshd reload fails keeps the old release and reloads the old drop-in" {
  mkdir -p -- "$R/run/systemd/system"
  fake_reply -- systemctl
  install_sh
  first="$(link current)"
  printf '# old\n' >"$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf"
  bump 0.2.0
  : >"$FAKE_DIR/calls.log"
  # Both units refuse the new drop-in; the reload with the old one back succeeds
  fake_reply -s 1 -- systemctl reload ssh.service
  fake_reply -s 0 -n 2 -- systemctl reload ssh.service
  fake_reply -s 1 -- systemctl reload sshd.service
  run --separate-stderr install_sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"could not reload sshd; the previous sshd drop-in is back and nothing switched"* ]]
  [[ "$stderr" != *"either"* ]]
  [[ "$stderr" != *"--rollback"* ]]
  [ "$(fake_calls systemctl | grep -c '^systemctl reload ssh.service$')" -eq 2 ]
  [ "$(link current)" = "$first" ]
  refute test -e "$P/previous-release"
  [ "$(cat "$R/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf")" = '# old' ]
  [ -z "$(find "$R/etc/ssh/sshd_config.d" -name '*.prev.*')" ]
  [[ "$stderr" == *"removed the release 0.2.0-"* ]]
  [ "$(find "$P/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]
  [ "$(ping_active)" = 0.1.0-dev ]
}

@test "with systemd: a timer that cannot be enabled is a warning, not a failed install" {
  mkdir -p -- "$R/run/systemd/system"
  fake_reply -- systemctl
  fake_reply -s 1 -e 'Failed to enable unit' -- systemctl enable
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"could not enable fnkc-ctl-sh-trust-root.timer"* ]]
}

@test "without systemd: no units, and a warning to refresh the trust root by hand" {
  run --separate-stderr install_sh
  [ "$status" -eq 0 ]
  refute test -e "$R/etc/systemd/system/fnkc-ctl-sh-trust-root.timer"
  [[ "$stderr" == *"no systemd: refresh the trust root weekly yourself"* ]]
  refute_called systemctl
}
