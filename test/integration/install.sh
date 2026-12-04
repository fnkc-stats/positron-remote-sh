#!/usr/bin/env bash
# Integration (CI, the runner's Docker): server/install.sh as root in a disposable Ubuntu container, with the real
# filesystem, useradd, setpriv, sshd -t/-T and the installed program. Docker and gh inside are stubs (the installer
# only asks them whether they run). Checks:
#   1. a fresh install: release with a MANIFEST, current, /etc/fnkc-ctl-sh (keys root-owned 755), the account in group
#      docker, the sshd drop-in in force; the program runs as admin (check-config, add-user) and as the forced command
#      (ping as the account answers with the installed version)
#   2. an upgrade keeps the old release as previous-release; the program then reports the new version
#   3. --rollback --yes switches back (ping reports the old version); an interrupted switch is completed by the next
#      run; the same bundle again switches nothing
#
# Fixed container name: do not run this next to another copy of itself on one Docker host.
set -euo pipefail
shopt -s inherit_errexit

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=test/helpers/versions.bash
source "$REPO/test/helpers/versions.bash"
C=fnkcsh-it-install
P=/opt/fnkc-ctl-sh

cleanup() { docker rm -f -- "$C" >/dev/null 2>&1 || true; }
trap cleanup EXIT
step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}
# cx <command...>: run in the container as root
cx() { docker exec -i -- "$C" "$@"; }
# ping_version: the version `ping` reports through the forced command, run as the gateway account
ping_version() {
  cx setpriv --reuid=fnkcsh --regid=fnkcsh --init-groups -- \
    env SSH_ORIGINAL_COMMAND='fnkc-ctl agent ping' "$P/fnkc-ctl" serve --user alice | jq -r .result.version
}

cleanup
step "container from $TEST_UBUNTU_IMAGE"
docker run -d --name "$C" -- "$TEST_UBUNTU_IMAGE" sleep infinity >/dev/null
cx bash -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  openssh-server jq util-linux tar gzip coreutils passwd >/dev/null'
cx groupadd --system docker
cx mkdir -p /run/sshd
cx sh -c 'printf "#!/bin/sh\nexit 0\n" >/usr/local/bin/docker && printf "#!/bin/sh\nexit 0\n" >/usr/local/bin/gh &&
  chmod 755 /usr/local/bin/docker /usr/local/bin/gh'
cx mkdir -p /bundle
docker cp -- "$REPO/server" "$C:/bundle/server"
docker cp -- "$REPO/container" "$C:/bundle/container"
cx chown -R root:root /bundle

step "fresh install"
cx /bundle/server/install.sh
first="$(cx readlink "$P/current")"
[[ "$first" =~ ^releases/[A-Za-z0-9.+-]+-[0-9a-f]{12}$ ]] || fail "current: $first"
cx sh -c "cd $P/$first && sha256sum --quiet --strict -c MANIFEST" || fail "MANIFEST does not verify"
[[ "$(cx stat -c '%U %a' /etc/fnkc-ctl-sh/keys)" == "root 755" ]] || fail "keys dir owner/mode"
lock_dir="$(cx "$P/fnkc-ctl" admin check-config | jq -er .lockDir)"
[[ "$(cx stat -c '%U %a' -- "$lock_dir")" == "fnkcsh 700" ]] || fail "lock dir owner/mode"
# Output captured first: grep -q quits early, and the broken pipe would fail docker exec under pipefail
groups="$(cx id -nG fnkcsh)"
grep -qw docker <<<"$groups" || fail "fnkcsh is not in group docker"
policy="$(cx sshd -T -C user=fnkcsh,host=localhost,addr=127.0.0.1)"
grep -qx 'disableforwarding yes' <<<"$policy" || fail "sshd policy"
cx "$P/fnkc-ctl" admin check-config | jq -e '.keysDir == "/etc/fnkc-ctl-sh/keys"' >/dev/null || fail "check-config"
cx ssh-keygen -q -t ed25519 -N '' -C alice@ci -f /tmp/alice
cx "$P/fnkc-ctl" admin add-user alice /tmp/alice.pub
cx grep -q "command=\"$P/fnkc-ctl serve --user alice\",restrict" /home/fnkcsh/.ssh/authorized_keys ||
  fail "authorized_keys line"
v1="$(ping_version)"
[[ "$v1" == "$(cat -- "$REPO/server/VERSION")" ]] || fail "ping version: $v1"

step "upgrade"
cx sh -c 'echo 9.9.9-it >/bundle/server/VERSION'
cx /bundle/server/install.sh
second="$(cx readlink "$P/current")"
[[ "$second" == releases/9.9.9-it-* ]] || fail "current after upgrade: $second"
[[ "$(cx readlink "$P/previous-release")" == "$first" ]] || fail "previous-release after upgrade"
[[ "$(ping_version)" == 9.9.9-it ]] || fail "ping after upgrade"

step "rollback"
cx "$P/install.sh" --rollback --yes
[[ "$(cx readlink "$P/current")" == "$first" ]] || fail "current after rollback"
[[ "$(ping_version)" == "$v1" ]] || fail "ping after rollback"

step "interrupted switch (previous-release set, current not yet)"
cx ln -sfn -- "$first" "$P/previous-release"
cx sh -c "printf '%s\n' '$second' '$first' '$first' '$second' >$P/.release-switch"
out="$(cx "$P/install.sh" --rollback --yes)"
[[ "$out" == *"Completed an interrupted switch"* ]] || fail "recovery: $out"
[[ "$(cx readlink "$P/current")" == "$second" && "$(cx readlink "$P/previous-release")" == "$first" ]] ||
  fail "links after recovery"

step "same bundle again"
out="$(cx /bundle/server/install.sh)"
[[ "$out" == *"is installed already"* ]] || fail "reinstall: $out"
[[ "$(cx readlink "$P/current")" == "$second" ]] || fail "current after reinstall"

printf '\nOK: install, upgrade, rollback, recovery\n'
