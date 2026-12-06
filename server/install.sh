#!/usr/bin/env bash
# Installs fnkc-ctl (positron-remote-sh) on a Linux server. Run as root from the unpacked server bundle (its server/
# and container/ directories; a checkout of this repository works the same way):
#   sudo ./server/install.sh
# Unpack it where no other user can write: the installer copies what it finds there as root.
# Safe to run again (to update): settings and users are kept, and the replaced release is kept for a rollback:
#   sudo /opt/fnkc-ctl-sh/install.sh --rollback [--yes]   swaps the active and the previous release (again: back)
# Without GitHub access, give it a trust root made on a computer with gh (gh attestation trusted-root > file):
#   sudo FNKC_TRUSTED_ROOT=trusted-root.jsonl ./server/install.sh
#
# What it sets up (names distinct from positron-remote's, so both run on one host: docs/plan.md decisions 4 and 8):
#   /opt/fnkc-ctl-sh/releases/<version>-<checksum>/   one release: server/, container/ and a MANIFEST of checksums
#   /opt/fnkc-ctl-sh/current, previous-release        links to the active release and the one it replaced
#   /opt/fnkc-ctl-sh/fnkc-ctl                         the program (forced command in authorized_keys, and for admins:
#                                                     sudo /opt/fnkc-ctl-sh/fnkc-ctl admin ...); no command is put
#                                                     on PATH, because positron-remote's is /usr/local/bin/fnkc-ctl
#   /opt/fnkc-ctl-sh/install.sh                       a copy of the newest installer (for --rollback)
#   /etc/fnkc-ctl-sh/agent.json                       settings (created once from server/agent.example.json)
#   /etc/fnkc-ctl-sh/keys/                            users' public keys, root-owned, mode 755
#   /etc/fnkc-ctl-sh/trusted-root.jsonl               GitHub's Sigstore trust root for offline provenance checks,
#                                                     fetched by server/refresh-trust-root.sh (kept if that fails)
#   /etc/systemd/system/fnkc-ctl-sh-trust-root.{service,timer}   refreshes that trust root weekly
#   /etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf        no forwarding, no TTY for the gateway account
#   account fnkcsh in group docker                    users log in as it; their key only runs `fnkc-ctl serve`
# Requirements: bash 5, Docker, OpenSSH server, util-linux (flock, setpriv), getent, coreutils, GNU tar, gzip, jq, gh.
#
# FNKC_INSTALL_TEST_ROOT (tests only) puts every path under that directory and skips nothing else.

# Before anything bash 4.4+ would need: a clear message on an old bash (the server program needs 5).
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 5 ]; then
  echo "Error: bash 5 or newer is required" >&2
  exit 1
fi
set -euo pipefail
shopt -s inherit_errexit
umask 022
export LC_ALL=C

R="${FNKC_INSTALL_TEST_ROOT:-}"
if [[ -n "$R" && ! "$R" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
  echo "Error: FNKC_INSTALL_TEST_ROOT must be a plain absolute path" >&2
  exit 1
fi
HERE="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="$R/opt/fnkc-ctl-sh"
ETC="$R/etc/fnkc-ctl-sh"
SSH_DIR="$R/etc/ssh"
DROPIN="$SSH_DIR/sshd_config.d/00-fnkc-ctl-sh.conf"
SYSTEMD_RUN="$R/run/systemd/system"
SYSTEMD_UNITS="$R/etc/systemd/system"
# trustedRootFile must be this path: check-config refuses any other, so the units below never need to follow it.
TRUST_ROOT="$ETC/trusted-root.jsonl"
TRUST_UNIT=fnkc-ctl-sh-trust-root
PROGRAM="$PREFIX/fnkc-ctl"
SWITCH="$PREFIX/.release-switch"
# Files a release cannot work without; each must be listed in its MANIFEST.
REQUIRED=(server/fnkc-ctl server/VERSION server/install.sh server/agent.example.json server/lib/core.sh server/lib/serve.sh
  container/entrypoint.sh)
# Files run as programs: always mode 0755 in a release, whatever their mode in the bundle (complete() checks it).
EXECUTABLES=(server/fnkc-ctl server/install.sh server/refresh-trust-root.sh)
FILE_RE='^(server|container)(/[A-Za-z0-9_][A-Za-z0-9._-]*|/\.gitkeep)+$'
ID_RE='^[A-Za-z0-9][A-Za-z0-9.+-]{0,63}-[0-9a-f]{12}$'
readonly ACCOUNT=fnkcsh

say() { printf '==> %s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}
journal_install() {
  local command="$1" fields="$2"
  if ! command -v logger >/dev/null || ! logger -t fnkc-ctl-sh -p user.info -- "command=$command $fields"; then
    warn "could not journal $command (logger missing or failed)"
  fi
}
# relink <link> <target>: points the link at the target in one step (a new link renamed over the old one)
relink() { ln -sfn -- "$2" "$1.new.$$" && mv -Tf -- "$1.new.$$" "$1"; }
# write_file <path> <mode>: stdin into the file in one step (temp file, mode, rename)
write_file() { cat >"$1.new.$$" && chmod -- "$2" "$1.new.$$" && mv -Tf -- "$1.new.$$" "$1"; }
# root_dir <dir>: the directory exists, is no link, and is root-owned with mode 755
root_dir() {
  [[ ! -L "$1" ]] || die "$1 is a symbolic link; remove it and run install.sh again"
  install -d -m 0755 -- "$1"
  chown root:root -- "$1"
  chmod 0755 -- "$1"
}

# version_of <release dir>: the version in its server/VERSION, or "unknown"
version_of() {
  local v=''
  IFS= read -r v <"$1/server/VERSION" 2>/dev/null || true
  if [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9.+-]{0,63}$ ]]; then printf '%s\n' "$v"; else echo unknown; fi
}

# complete <dir>: the release directory holds exactly the files its MANIFEST lists, with those checksums, every
# required file among them, and nothing else (no links, no unlisted files); no directory is group or other writable
# (a set-group-ID bit inherited from the parent is fine), files have mode 0644 or 0755 and EXECUTABLES 0755, as stage()
# leaves them (a release with other modes is staged again)
complete() {
  local dir="$1" listed actual f
  [[ -d "$dir" && ! -L "$dir" && -f "$dir/MANIFEST" && ! -L "$dir/MANIFEST" ]] || return 1
  (cd -- "$dir" && sha256sum --quiet --strict -c MANIFEST) >/dev/null 2>&1 || return 1
  listed="$(cut -c67- -- "$dir/MANIFEST" | sort)" || return 1
  actual="$(cd -- "$dir" && find . -mindepth 1 ! -type d ! -path ./MANIFEST -printf '%P\n' | sort)" || return 1
  [[ -n "$listed" && "$listed" == "$actual" ]] || return 1
  [[ -z "$(cd -- "$dir" && find . -mindepth 1 ! -type d ! -type f -print -quit)" ]] || return 1
  for f in "${REQUIRED[@]}"; do grep -qxF -- "$f" <<<"$listed" || return 1; done
  [[ -z "$(cd -- "$dir" && find . \( -type d -perm /0022 -o -type f ! -perm 0644 ! -perm 0755 \) -print -quit)" ]] ||
    return 1
  for f in "${EXECUTABLES[@]}"; do
    if grep -qxF -- "$f" <<<"$listed"; then [[ -n "$(find "$dir/$f" -maxdepth 0 -perm 0755)" ]] || return 1; fi
  done
}

# is_release <link target>: releases/<id> naming a release directory
is_release() { [[ "$1" =~ ^releases/[A-Za-z0-9.+-]+$ && -d "$PREFIX/$1" && ! -L "$PREFIX/$1" ]]; }
# release_of <link>: the release directory $PREFIX/<link> points to (current or previous-release), or nothing
release_of() {
  local t
  t="$(readlink -- "$PREFIX/$1" 2>/dev/null)" || return 0
  if is_release "$t"; then printf '%s\n' "$PREFIX/$t"; fi
}

# switch_to <current> <previous>: points current and previous-release (unless <previous> is empty) at those releases
# (releases/<id>). Two renames, so the intended pair and the one before it are written to $SWITCH first: a run
# stopped between them is completed (or undone) by the next run, under the lock, before anything reads or prunes the
# releases. Without it both links could name one release, and the other one, named by neither, would be pruned.
switch_to() {
  local old_cur old_prev
  old_cur="$(readlink -- "$PREFIX/current" 2>/dev/null || true)"
  old_prev="$(readlink -- "$PREFIX/previous-release" 2>/dev/null || true)"
  printf '%s\n' "$1" "$2" "$old_cur" "$old_prev" | write_file "$SWITCH" 0644
  if [[ -n "$2" ]]; then relink "$PREFIX/previous-release" "$2"; fi
  relink "$PREFIX/current" "$1"
  rm -f -- "$SWITCH"
}

# recover_switch: completes a switch an earlier run left unfinished (or undoes it, if its new release is gone or
# incomplete); sets RECOVERED. A record that matches neither the links before nor after that switch is stale: dropped.
RECOVERED=0
recover_switch() {
  rm -f -- "$SWITCH".new.* "$PREFIX/current".new.* "$PREFIX/previous-release".new.*
  [[ -f "$SWITCH" ]] || return 0
  local want_cur='' want_prev='' old_cur='' old_prev='' now_cur now_prev
  { IFS= read -r want_cur && IFS= read -r want_prev && IFS= read -r old_cur && IFS= read -r old_prev; } <"$SWITCH" ||
    true
  now_cur="$(readlink -- "$PREFIX/current" 2>/dev/null || true)"
  now_prev="$(readlink -- "$PREFIX/previous-release" 2>/dev/null || true)"
  if { [[ "$now_cur" != "$want_cur" && "$now_cur" != "$old_cur" ]]; } ||
    { [[ "$now_prev" != "$old_prev" ]] && { [[ -z "$want_prev" ]] || [[ "$now_prev" != "$want_prev" ]]; }; }; then
    warn "$SWITCH records a release switch that does not match current and previous-release (changed by hand since?): ignored"
  elif [[ "$now_cur" == "$want_cur" ]] && { [[ -z "$want_prev" ]] || [[ "$now_prev" == "$want_prev" ]]; }; then
    : # the switch had finished
  elif is_release "$want_cur" && complete "$PREFIX/$want_cur" && { [[ -z "$want_prev" ]] || is_release "$want_prev"; }; then
    if [[ -n "$want_prev" ]]; then relink "$PREFIX/previous-release" "$want_prev"; fi
    relink "$PREFIX/current" "$want_cur"
    say "Completed an interrupted switch of releases: ${want_cur#releases/} is active${want_prev:+, ${want_prev#releases/} the previous release}"
    journal_install switch-recovery "outcome=completed release=${want_cur#releases/}"
    RECOVERED=1
  elif is_release "$old_cur" && { [[ -z "$old_prev" ]] || is_release "$old_prev"; }; then
    if [[ -n "$old_prev" ]]; then relink "$PREFIX/previous-release" "$old_prev"; fi
    relink "$PREFIX/current" "$old_cur"
    say "Undid an interrupted switch of releases (${want_cur#releases/} is missing or incomplete): ${old_cur#releases/} is active again"
    journal_install switch-recovery "outcome=undone release=${old_cur#releases/}"
    RECOVERED=1
  else
    warn "an interrupted switch of releases ($SWITCH) can be neither completed nor undone: its releases are gone"
  fi
  rm -f -- "$SWITCH"
}

# stage <bundle dir>: its server/ and container/ as a complete release in $PREFIX/releases; prints the directory.
# Called as x="$(stage ...)" || die: every step is checked here (errexit is off in that context).
stage() {
  local src="$1" tmp id dir f odd mode
  local -a files=()
  odd="$(cd -- "$src" && find server container -mindepth 1 ! -type d ! -type f -print -quit)" || return 1
  [[ -z "$odd" ]] || {
    warn "the bundle has a link or special file ($odd); only regular files can be installed"
    return 1
  }
  mapfile -t files < <(cd -- "$src" && find server container -type f -print | sort)
  ((${#files[@]})) || return 1
  for f in "${files[@]}"; do
    [[ "$f" =~ $FILE_RE ]] || {
      warn "the bundle has a file with an unexpected name: $(printf '%q' "$f")"
      return 1
    }
  done
  tmp="$(mktemp -d -- "$PREFIX/releases/.staging.XXXXXX")" && [[ -d "$tmp" ]] || return 1
  for f in "${files[@]}"; do
    mode=0644
    if [[ -x "$src/$f" || " ${EXECUTABLES[*]} " == *" $f "* ]]; then mode=0755; fi
    # -P and the check after it: a file swapped for a link since the check above is never followed (as root)
    if ! mkdir -p -- "$tmp/${f%/*}" || ! cp -P -- "$src/$f" "$tmp/$f" || [[ -L "$tmp/$f" || ! -f "$tmp/$f" ]] ||
      ! chmod -- "$mode" "$tmp/$f"; then
      rm -rf -- "$tmp"
      return 1
    fi
  done
  if ! { (cd -- "$tmp" && sha256sum -- "${files[@]}" >MANIFEST) && chmod 0644 -- "$tmp/MANIFEST" &&
    find "$tmp" -type d -exec chmod 0755 -- {} + && sync -f -- "$tmp/MANIFEST" && complete "$tmp"; }; then
    rm -rf -- "$tmp"
    return 1
  fi
  id="$(version_of "$tmp")-$(sha256sum -- "$tmp/MANIFEST" | cut -c1-12)"
  [[ "$id" =~ $ID_RE && "$id" != unknown-* ]] || {
    rm -rf -- "$tmp"
    warn "server/VERSION does not hold a version"
    return 1
  }
  dir="$PREFIX/releases/$id"
  if [[ -d "$dir" ]] && complete "$dir"; then
    rm -rf -- "$tmp"
  else
    # A damaged release of the same files is replaced whole
    if [[ -e "$dir" || -L "$dir" ]] && ! mv -T -- "$dir" "$tmp.damaged"; then
      rm -rf -- "$tmp"
      return 1
    fi
    mv -T -- "$tmp" "$dir" || {
      rm -rf -- "$tmp"
      return 1
    }
    rm -rf -- "$tmp.damaged"
  fi
  printf '%s\n' "$dir"
}

ROLLBACK=0
YES=0
while (($#)); do
  case "$1" in
    --rollback) ROLLBACK=1 ;;
    --yes) YES=1 ;;
    --account) die "--account was removed; the gateway account is $ACCOUNT" ;;
    *) die "unknown option $(printf '%q' "$1") (options: --rollback [--yes])" ;;
  esac
  shift
done
[[ "$(id -u)" == 0 ]] || die "run as root (sudo $0)"
command -v flock >/dev/null || die "flock (util-linux) is required"

# One installer at a time: two of them would each switch the release under the other
[[ ! -L "$PREFIX" ]] || die "$PREFIX is a symbolic link; it must be a directory"
root_dir "$PREFIX"
root_dir "$PREFIX/releases"
exec 9>"$PREFIX/.install.lock"
flock -n 9 || die "another install.sh is running (lock $PREFIX/.install.lock)"
recover_switch

if ((ROLLBACK)); then
  if ((RECOVERED)); then
    say "fnkc-ctl $(version_of "$PREFIX/current") is active; nothing else changed (run --rollback again to swap it with the previous release)"
    exit 0
  fi
  cur="$(release_of current)"
  [[ -n "$cur" ]] || die "$PREFIX has no installed release to roll back from: run install.sh from an unpacked server bundle"
  prev="$(release_of previous-release)"
  [[ -n "$prev" && "$prev" != "$cur" ]] || die "there is no previous release in $PREFIX to roll back to"
  complete "$prev" ||
    die "the previous release ${prev##*/} is incomplete or its files changed (cd $prev && sha256sum -c MANIFEST); nothing changed"
  current="$(version_of "$cur")"
  previous="$(version_of "$prev")"
  printf 'Active:   fnkc-ctl %s (release %s)\nPrevious: fnkc-ctl %s (release %s)\n' "$current" "${cur##*/}" "$previous" "${prev##*/}"
  echo 'Running projects keep running; settings, users and images stay as they are. Running this again rolls forward.'
  if ((! YES)); then
    [[ -t 0 ]] || die "confirmation needed: run this in a terminal, or add --yes"
    read -r -p "Roll back to $previous? [y/N] " answer
    case "$answer" in
      y | Y | yes | YES) ;;
      *)
        echo 'Nothing changed.'
        exit 0
        ;;
    esac
  fi
  # One rename switches the whole program; the replaced release becomes the previous one, for rolling forward
  switch_to "releases/${prev##*/}" "releases/${cur##*/}"
  journal_install rollback "release=${prev##*/} previous=${cur##*/}"
  say "Rolled back: fnkc-ctl $previous is active (fnkc-ctl $current is kept as the previous release)"
  echo 'Users whose extension needs the newer server see that in its setup check: they install the matching older'
  echo 'extension from the GitHub releases until the server is upgraded again.'
  exit 0
fi

BUNDLE="$(cd -P -- "$HERE/.." && pwd)"
[[ "$HERE" != "$PREFIX" ]] || die "run the installer from an unpacked server bundle; here it only rolls back (--rollback)"
# Leave an older custom account's SSH restrictions in place until the administrator has migrated it.
[[ ! -L "$DROPIN" ]] || die "$DROPIN is a symbolic link"
if [[ -f "$DROPIN" ]] && ! awk -v account="$ACCOUNT" '
  tolower($1) == "match" && tolower($2) == "user" && $3 != account { exit 1 }
' "$DROPIN"; then
  die "$DROPIN uses a gateway account other than $ACCOUNT or could not be read; see the installation section in docs/operations.md before upgrading"
fi
for f in "${REQUIRED[@]}" server/lib/restic-check.sh; do
  [[ -f "$BUNDLE/$f" ]] || die "$f not found in $BUNDLE (unpack the whole server bundle)"
done

# Dependencies (docs/plan.md «What changes»): what the program and the admin commands run
say "Checking dependencies"
v="$(/bin/bash -c 'printf %s "${BASH_VERSINFO[0]}"' 2>/dev/null || true)"
[[ "$v" =~ ^[0-9]+$ ]] && ((v >= 5)) || die "/bin/bash must be bash 5 or newer (the program runs as /bin/bash -p)"
for c in setpriv getent sha256sum timeout jq; do
  command -v "$c" >/dev/null || die "$c is required (packages: util-linux, libc-bin, coreutils, jq)"
done
command -v gzip >/dev/null || die "gzip is required (compressed image layers are checked with it)"
tar --version 2>/dev/null | head -n 1 | grep -q 'GNU tar' || die "GNU tar is required (image uploads are checked with it)"
command -v sshd >/dev/null || die "the OpenSSH server (sshd) is required"
grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*' -- "$SSH_DIR/sshd_config" ||
  die 'sshd_config must include /etc/ssh/sshd_config.d/*.conf before any Match block'
command -v gh >/dev/null || die "GitHub CLI is required to verify offline image attestations (https://cli.github.com/)"
command -v docker >/dev/null || die "Docker is not installed (https://docs.docker.com/engine/install/)"
docker info >/dev/null 2>&1 || die "Docker is not running (systemctl enable --now docker)"
getent group docker >/dev/null || die "there is no docker group"
# Each project has its own bridge network, kept while the project is stopped, and positron-remote's projects use the
# same pools: Docker's default address pools hold about 30 networks (docs/admin-setup.md, default-address-pools).
DAEMON_JSON="$R/etc/docker/daemon.json"
if ! jq -e '."default-address-pools" | type == "array" and length > 0' -- "$DAEMON_JSON" >/dev/null 2>&1; then
  warn "default-address-pools is not set in $DAEMON_JSON: Docker's default pools hold about 30 networks, and every project keeps one (stopped ones too, positron-remote's as well); starts then fail with \"no free address range\". Set it (docs/admin-setup.md) and restart Docker, unless dockerd gets --default-address-pool"
fi

# A trust root given by the admin is checked before anything changes; it is installed with the rest of /etc below
FROM_ROOT="${FNKC_TRUSTED_ROOT:-}"
if [[ -n "$FROM_ROOT" ]]; then
  [[ -f "$FROM_ROOT" && -r "$FROM_ROOT" ]] || die "FNKC_TRUSTED_ROOT: no such file: $FROM_ROOT"
  check_dir="$(mktemp -d)"
  if ! "$BUNDLE/server/refresh-trust-root.sh" --from "$FROM_ROOT" "$check_dir/trusted-root.jsonl" >/dev/null; then
    rm -rf -- "$check_dir"
    die "FNKC_TRUSTED_ROOT: $FROM_ROOT is not a trust root (make it with: gh attestation trusted-root > trusted-root.jsonl); nothing changed"
  fi
  rm -rf -- "$check_dir"
fi

# The whole new release is staged and checked before anything switches to it
new="$(stage "$BUNDLE")" || die "could not stage the release in $PREFIX/releases (disk full?); nothing changed"
old="$(release_of current)"

# A candidate that fails before the switch is removed, so it does not wait in releases/ for the next successful run;
# not when a link names it (the same bundle again, or the previous release installed again). $new is the directory
# stage() made under the root-owned releases/ (its name checked by ID_RE); a link there is never followed.
CANDIDATE="$new"
drop_candidate() {
  local status=$?
  ((status != 0)) && [[ -n "$CANDIDATE" ]] || return 0
  [[ "$CANDIDATE" != "$(release_of current)" && "$CANDIDATE" != "$(release_of previous-release)" ]] || return 0
  if [[ -d "$CANDIDATE" && ! -L "$CANDIDATE" ]]; then
    rm -rf -- "$CANDIDATE" && warn "removed the release ${CANDIDATE##*/}, which failed before the switch"
  fi
}
trap drop_candidate EXIT

if ! getent passwd -- "$ACCOUNT" >/dev/null; then
  say "Creating the account '$ACCOUNT' (no password; only keys added with sudo $PROGRAM admin add-user)"
  useradd --system --create-home --shell /bin/sh -- "$ACCOUNT"
fi
IFS=: read -r a_name _ a_uid a_gid _ a_home _ < <(getent passwd -- "$ACCOUNT") || die "no account '$ACCOUNT'"
[[ "$a_name" == "$ACCOUNT" && "$a_uid" =~ ^[1-9][0-9]*$ && "$a_gid" =~ ^[0-9]+$ ]] ||
  die "account $ACCOUNT: unexpected passwd entry (it must be an ordinary account, not root)"
[[ "$a_home" =~ ^/[A-Za-z0-9._/-]*$ ]] || die "account $ACCOUNT has no plain absolute home directory"
usermod -a -G docker -- "$ACCOUNT"
# Runs as the account with its groups (docker included), so nothing under its home is touched as root
as_account() { setpriv --reuid="$a_uid" --regid="$a_gid" --init-groups -- "$@"; }
as_account mkdir -p -m 0700 -- "$a_home/.ssh" || die "could not create $a_home/.ssh as $ACCOUNT"
as_account chmod 0700 -- "$a_home/.ssh"

say "Setting up $ETC"
root_dir "$ETC"
root_dir "$ETC/keys"
if [[ -L "$ETC/agent.json" ]]; then
  die "$ETC/agent.json is a symbolic link; replace it with the file itself"
elif [[ ! -e "$ETC/agent.json" ]]; then
  say "Creating $ETC/agent.json (edit: allowed images, limits, idle time)"
  write_file "$ETC/agent.json" 0644 <"$new/server/agent.example.json"
else
  say "Keeping the existing $ETC/agent.json"
fi

# The new release must work with this host's settings before current switches to it: until then the active release,
# the previous one and both links stay as they are, so a candidate that rejects agent.json changes nothing.
say "Checking fnkc-ctl $(version_of "$new") as $ACCOUNT before switching to it"
[[ -x "$new/server/fnkc-ctl" ]] || die "$new/server/fnkc-ctl is not executable; nothing switched"
as_account docker info >/dev/null 2>&1 ||
  die "$ACCOUNT cannot use Docker (check the docker socket's group); nothing switched"
# Read as the gateway reads it: a mistake here would otherwise first show in every user's next request
config="$(as_account "$new/server/fnkc-ctl" admin check-config --account "$ACCOUNT" "$ETC/agent.json")" ||
  die "fnkc-ctl $(version_of "$new") refuses $ETC/agent.json; nothing switched. Fix what it reports above and run the installer again (it checks the file with the new release before switching)"
lock_dir="$(jq -er .lockDir <<<"$config")" || die "could not read lockDir from $ETC/agent.json; nothing switched"
# The account can safely create the directory; leave existing lock files and permissions alone.
as_account mkdir -p -m 0700 -- "$lock_dir" ||
  die "lockDir: $ACCOUNT cannot create or access $lock_dir; nothing switched"
[[ "$(as_account stat -L -c '%u:%a:%F' -- "$lock_dir")" == "$a_uid:700:directory" ]] ||
  die "lockDir: $lock_dir must be a directory owned by $ACCOUNT with mode 700; fix its ownership or permissions and rerun the installer; nothing switched"

# shellcheck source=server/lib/restic-check.sh
source "$new/server/lib/restic-check.sh"
warn_if_restic_unavailable

# The sshd drop-in is a host check too, so it comes before the switch: the previous drop-in is kept until sshd -t,
# the effective policy and the reload have passed, and any of them failing puts it back and stops the install with
# the active release unchanged. The drop-in names no release, so --rollback has nothing to reconcile in sshd.
say "Configuring sshd for $ACCOUNT"
install -d -m 0755 -- "$SSH_DIR/sshd_config.d"
[[ ! -L "$DROPIN" ]] || die "$DROPIN is a symbolic link"
# Copies a killed run left behind (not *.conf, so sshd never read them); this run holds the installer lock
rm -f -- "$DROPIN".prev.*
saved=''
if [[ -f "$DROPIN" ]]; then
  saved="$DROPIN.prev.$$"
  cp -p -- "$DROPIN" "$saved"
fi
HAS_SYSTEMD=0
if command -v systemctl >/dev/null && [[ -d "$SYSTEMD_RUN" ]]; then HAS_SYSTEMD=1; fi
reload_sshd() { systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service; }
# ssh_refused <message> [reload]: puts the previous drop-in back (or removes the new one when there was none), with
# "reload" also reloads sshd, which may have read the new one, and stops before anything switched. Called after ||,
# where errexit is off: every step is checked here.
ssh_refused() {
  if [[ -n "$saved" ]]; then
    mv -Tf -- "$saved" "$DROPIN" || warn "could not put the previous drop-in back from $saved"
  else
    rm -f -- "$DROPIN" || warn "could not remove the new drop-in $DROPIN"
  fi
  if [[ "${2:-}" == reload ]] && ! reload_sshd; then
    warn 'could not reload sshd with the previous drop-in either: check it with sudo sshd -t and reload sshd before users connect'
  fi
  die "$1; the previous sshd drop-in is back and nothing switched"
}
write_file "$DROPIN" 0644 <<EOF_SSH || ssh_refused "could not write $DROPIN"
# Written by $PREFIX/install.sh: the gateway account $ACCOUNT runs only its forced command.
Match User $ACCOUNT
    DisableForwarding yes
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    PermitTunnel no
    PermitTTY no
    X11Forwarding no
Match all
EOF_SSH
# A configuration sshd refuses would stop it on its next restart
sshd -t || ssh_refused 'sshd configuration validation failed (sshd -t)'
effective="$(sshd -T -C "user=$ACCOUNT,host=localhost,addr=127.0.0.1")" || ssh_refused 'sshd -T failed'
grep -qx 'disableforwarding yes' <<<"$effective" ||
  ssh_refused 'the effective sshd policy for the gateway does not disable forwarding (an earlier Match block?)'
grep -qx 'permituserenvironment no' <<<"$effective" || ssh_refused 'PermitUserEnvironment must be no for the gateway'
if awk '$1 == "acceptenv" {for (i = 2; i <= NF; i++) if ($i != "LANG" && $i != "LC_*" && $i != "TZ") bad = 1} END {exit !bad}' <<<"$effective"; then
  ssh_refused 'AcceptEnv may only allow LANG, LC_* and TZ for the gateway'
fi
if ((HAS_SYSTEMD)); then
  reload_sshd || ssh_refused 'could not reload sshd' reload
else
  warn "no systemd: reload sshd yourself before users connect"
fi
[[ -z "$saved" ]] || rm -f -- "$saved"

# A failure after the switch leaves the new release active: say how to go back (the candidate is no longer dropped)
CANDIDATE=''
SWITCHED_FROM=''
after_switch() {
  local status=$?
  ((status != 0)) || return 0
  if [[ -n "$SWITCHED_FROM" ]]; then
    printf 'The install stopped after switching to fnkc-ctl %s. Fix the error and run it again, or go back to fnkc-ctl %s: sudo %s/install.sh --rollback\n' \
      "$(version_of "$new")" "$(version_of "$SWITCHED_FROM")" "$PREFIX" >&2
  fi
}
trap after_switch EXIT

if [[ "$old" == "$new" ]]; then
  say "fnkc-ctl $(version_of "$new") is installed already (release ${new##*/}); checking the rest of the setup"
else
  # The previous release is recorded with the new one, so --rollback always has a complete one
  if [[ -n "$old" ]]; then
    say "Keeping fnkc-ctl $(version_of "$old") as the previous release (sudo $PREFIX/install.sh --rollback)"
  fi
  say "Installing fnkc-ctl $(version_of "$new") (release ${new##*/})"
  SWITCHED_FROM="$old"
  switch_to "releases/${new##*/}" "${old:+releases/${old##*/}}"
fi
# The program: a fixed file that runs the active release's server/fnkc-ctl by its path through current, so that
# program finds its lib/ and container/ in the same release (a link here would make it look next to the link)
printf '#!/bin/bash -p\nexec %s/current/server/fnkc-ctl "$@"\n' "$PREFIX" | write_file "$PROGRAM" 0755
cp -- "$PREFIX/current/server/install.sh" "$PREFIX/install.sh.new.$$"
chmod 0755 -- "$PREFIX/install.sh.new.$$"
mv -Tf -- "$PREFIX/install.sh.new.$$" "$PREFIX/install.sh"

# The Sigstore trust root for offline provenance checks (requireProvenance): from FNKC_TRUSTED_ROOT, or downloaded with
# gh. A failed download keeps the installed file; with none, the install still succeeds (no image can be verified).
REFRESH="$PREFIX/current/server/refresh-trust-root.sh"
[[ ! -L "$TRUST_ROOT" ]] || die "$TRUST_ROOT is a symbolic link; replace it with the file itself"
if [[ -n "$FROM_ROOT" ]]; then
  say "Installing the trust root from $FROM_ROOT"
  "$REFRESH" --from "$FROM_ROOT" "$TRUST_ROOT" >/dev/null || die "could not install $FROM_ROOT as $TRUST_ROOT"
else
  say "Refreshing the Sigstore trust root (gh attestation trusted-root)"
  if timeout -k 10 120 "$REFRESH" "$TRUST_ROOT" >/dev/null; then
    :
  elif [[ -s "$TRUST_ROOT" ]]; then
    warn "could not refresh $TRUST_ROOT (no access to GitHub?); keeping the installed one, last refreshed $(date -u -r "$TRUST_ROOT" '+%Y-%m-%d')"
  else
    warn "$TRUST_ROOT is missing (no access to GitHub?): no image can be checked for provenance (requireProvenance). On a computer with gh run: gh attestation trusted-root > trusted-root.jsonl, copy the file here and run: sudo FNKC_TRUSTED_ROOT=trusted-root.jsonl $0 (or later: sudo $REFRESH --from trusted-root.jsonl)"
  fi
fi

# Sigstore rotates its keys, and a stale trust root refuses new attestations: a timer refreshes it weekly. The service
# runs as root (the file is root's) without capabilities, writes only /etc/fnkc-ctl-sh and its state directory (gh's
# cache), and has only the sockets gh needs. The units name the host paths (without the test root).
if command -v systemctl >/dev/null && [[ -d "$SYSTEMD_RUN" ]]; then
  say "Installing the weekly trust root refresh ($TRUST_UNIT.timer)"
  root_dir "$SYSTEMD_UNITS"
  unit_refresh="${REFRESH#"$R"}"
  unit_root="${TRUST_ROOT#"$R"}"
  unit_etc="${ETC#"$R"}"
  write_file "$SYSTEMD_UNITS/$TRUST_UNIT.service" 0644 <<EOF_SERVICE
# Written by fnkc-ctl-sh install.sh
[Unit]
Description=Refresh the Sigstore trust root for fnkc-ctl-sh image provenance checks
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$unit_refresh $unit_root
TimeoutStartSec=5min
UMask=0022
StateDirectory=$TRUST_UNIT
Environment=HOME=%S/$TRUST_UNIT GH_NO_UPDATE_NOTIFIER=1 GH_PROMPT_DISABLED=1
ProtectSystem=strict
ReadWritePaths=$unit_etc
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
CapabilityBoundingSet=
NoNewPrivileges=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
EOF_SERVICE
  write_file "$SYSTEMD_UNITS/$TRUST_UNIT.timer" 0644 <<EOF_TIMER
# Written by fnkc-ctl-sh install.sh
[Unit]
Description=Weekly refresh of the Sigstore trust root for fnkc-ctl-sh

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF_TIMER
  if ! systemctl daemon-reload || ! systemctl enable --now "$TRUST_UNIT.timer"; then
    warn "could not enable $TRUST_UNIT.timer: the trust root is not refreshed weekly (systemctl status $TRUST_UNIT.timer)"
  fi
else
  warn "no systemd: refresh the trust root weekly yourself (sudo $REFRESH), or images attested after Sigstore rotates its keys are refused"
fi

say "Checking the program as $ACCOUNT"
# Read as the gateway reads it, through the program file and current this time
as_account "$PROGRAM" admin check-config --account "$ACCOUNT" "$ETC/agent.json" >/dev/null ||
  die "fix $ETC/agent.json, then check it with: sudo $PROGRAM admin check-config --account $ACCOUNT $ETC/agent.json"

# The journal is the only record of who asked for what; the program writes it through logger(1) and does not fail a
# request when that is lost: send a marker as the account and look for it.
marker="install-probe-$(date +%s)-$$"
if ! command -v logger >/dev/null; then
  warn "logger is missing (util-linux or bsdutils): requests will leave no record in the journal"
elif ! as_account logger -t fnkc-ctl-sh -p user.info -- "command=install-probe marker=$marker"; then
  warn "logger failed for $ACCOUNT: requests will leave no record in the journal"
elif command -v journalctl >/dev/null; then
  found=''
  for _ in 1 2 3 4 5; do
    if journalctl -t fnkc-ctl-sh --since=-10min -o cat 2>/dev/null | grep -qF -- "marker=$marker"; then
      found=1
      break
    fi
    sleep 1
  done
  [[ -n "$found" ]] || warn "a test line from $ACCOUNT did not reach the journal (journalctl -t fnkc-ctl-sh)"
fi

# Only the active and the previous release are kept, once everything above has passed
keep_cur="$(release_of current)"
keep_prev="$(release_of previous-release)"
for d in "$PREFIX/releases/"* "$PREFIX/releases/".staging.*; do
  if [[ -e "$d" || -L "$d" ]] && [[ "$d" != "$keep_cur" && "$d" != "$keep_prev" ]]; then rm -rf -- "$d"; fi
done
journal_install install "release=${new##*/}${keep_prev:+ previous=${keep_prev##*/}}"

cat <<EOF

Done: fnkc-ctl $(version_of "$PREFIX/current") (release $(readlink -- "$PREFIX/current")). Next:
  1. Edit $ETC/agent.json if needed, then: sudo $PROGRAM admin check-config
  2. Add users: sudo $PROGRAM admin add-user anna /path/to/anna.pub
  3. Users connect as $ACCOUNT@$(hostname -f 2>/dev/null || hostname)
EOF
