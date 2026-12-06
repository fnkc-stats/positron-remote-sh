#!/usr/bin/env bash
# lock.sh: the gateway's host-wide locks with flock (docs/spec.md «Names», reference/lifecycle.md «Lock ordering and
# availability»; ported from positron-remote src/lock.ts).
#
#   source "$FNKC_LIB/lock.sh"
#
#   project_lock <user> <project>                 print the project lock name, project-<user>-<project>
#   lock_acquire [-m <wait message>] <name> [timeout seconds]
#                                                 take the lock; busy after the timeout (default 120 s)
#   lock_release <name>                           give it back (closes the descriptor)
#   with_lock [-m <wait message>] <name> <timeout seconds> -- <command...>
#                                                 acquire, run the command in this shell, release
#   is_lock_held <name>                           this process holds the lock
#
# Lock names: host, image-upload, image-store, project-<user>-<project>, and restore-<name> (server/volume-backup.sh,
# while it creates and fills the staging volume fnkcsh.restore.<name>). Each is the file <name>.kernel in
# FNKC_LOCK_DIR, else CFG_LOCK_DIR (agent.json lockDir, config.sh loaded first; request.sh sets FNKC_LOCK_DIR for
# every request, admin commands to the account's lockDir). Neither set: sourcing lock.sh dies. The files are never
# deleted: unlinking a locked inode would create a second lock domain, so two holders at once.
#
# Root (admin commands, volume-backup.sh) takes the same locks inside the gateway account's directory, which that
# account can change at any moment, so root never writes there: a missing lock file is created as the directory's
# owner (setpriv; a root-owned directory is refused), and every lock file is opened read-only (no create, no truncate)
# and must then be the regular file at its path. A planted or swapped-in symlink makes root neither create, truncate
# nor chown anything. As root a missing lock directory is refused (callers create it as the account first).
# Root's shell never opens the path itself either: a FIFO swapped in after the checks would block that open (admin
# commands and backups would hang) and a device would be opened as root. A short-lived helper opens it instead, as
# the directory's owner (setpriv --euid/--egid: the real uid stays 0, so the account can neither ptrace nor signal
# it), within FNKC_LOCK_OPEN_SECONDS; a FIFO only stalls the helper, which is killed. Root then takes its own
# descriptor through /proc/<helper>/fd/3, which reopens the inode the helper holds (no path lookup), and only when
# that inode is a regular file.
#
# Busy: when the lock is not free within the timeout, the process ends through `refuse --code busy` (core.sh) with
# exit status FNKC_BUSY_STATUS (75) and "fnkc-ctl-sh: operation is busy; timed out waiting for <file>" on stderr.
# Inside a gateway request (request.sh loaded) the message is also kept as $FNKC_REQ_DIR/busy, and serve answers a
# request that ends with status 75 with code "busy" and that message. A caller that catches the busy status (checkout
# reads it from stderr) is not affected: the file counts only when the request itself ends with 75. Any other flock
# failure dies with status 1.
#
# Release: the lock belongs to the open file description, so the kernel drops it when the last process holding the
# descriptor ends, however it ends (exit, die, a signal, kill -9); no trap is needed and none could catch kill -9.
# Children inherit the descriptor: a command started in the background while a lock is held keeps the lock until it
# ends. Never leave a background process running past lock_release.
#
# Lock order (reference/lifecycle.md): project-* before image-upload before image-store before host. A process
# holding a lock may only take locks later in this order and never the same lock twice (a second flock on the same
# file from this process would wait for itself); anything else is a programming error and dies before it can
# deadlock. Starts take project then host (admission) and, with pullImages, project then image-store; uploads take
# image-upload then image-store; image operations never take a project lock.
#
# Waiting: when the lock is taken at the first try and -m is given, the message goes to stderr once, never only to
# the journal (an upload says it waits for another upload, docs/spec.md «install-image stream»).

# shellcheck shell=bash
[[ -n "${FNKC_LOCK_LOADED:-}" ]] && return 0
FNKC_LOCK_LOADED=1

# shellcheck source=server/lib/names.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/names.sh"

readonly FNKC_LOCK_TIMEOUT=120
# How long root's open helper may take (see «Root» above).
readonly FNKC_LOCK_OPEN_SECONDS=10
# One default only: config.sh's lockDir. Set FNKC_LOCK_DIR or load config.sh before sourcing this file.
if [[ -z "${FNKC_LOCK_DIR:-}" ]]; then
  [[ -n "${CFG_LOCK_DIR:-}" ]] || die "lock.sh: no lock directory (set FNKC_LOCK_DIR or load config.sh first)"
  FNKC_LOCK_DIR="$CFG_LOCK_DIR"
fi

# Descriptor of each lock this process holds, by name.
declare -gA _FNKC_LOCK_FD=()

project_lock() {
  check_user "${1-}"
  check_project "${2-}"
  printf 'project-%s-%s\n' "$1" "$2"
}

# _lock_rank <name>: position in the lock order, or fail for a name that is not a lock.
_lock_rank() {
  case "${1-}" in
    host) printf '40\n' ;;
    image-store) printf '30\n' ;;
    image-upload) printf '20\n' ;;
    project-*)
      is_match "project-($FNKC_USER_RE)-($FNKC_PROJECT_RE)" "$1" 128 || return 1
      printf '10\n'
      ;;
    restore-*)
      is_match 'restore-[A-Za-z0-9][A-Za-z0-9_.-]{0,127}' "$1" 136 || return 1
      printf '10\n'
      ;;
    *) return 1 ;;
  esac
}

is_lock_held() {
  [[ -n "${_FNKC_LOCK_FD[${1:-}]+x}" ]]
}

# _lock_owner <dir>: "<uid>:<gid>" of the lock directory's owner; a directory owned by root is refused, it cannot be
# the gateway's.
_lock_owner() {
  local ids
  ids="$(stat -L -c '%u:%g' -- "$1")" || die "cannot read the owner of lock directory $1"
  is_match '[0-9]{1,10}:[0-9]{1,10}' "$ids" 21 || die "unexpected owner of lock directory $1"
  [[ "${ids%%:*}" != 0 ]] || die "refusing lock directory owned by root: $1"
  printf '%s\n' "$ids"
}

# _lock_open <euid> <dir> <path> [seconds]: open the lock file read-only; LOCK_OPEN_FD is the descriptor. As root
# (euid 0) through the helper described in «Root» above, which has <seconds> (default FNKC_LOCK_OPEN_SECONDS) to
# open it; a path that is not a regular file by then is refused without root ever opening it.
_lock_open() {
  local euid="$1" dir="$2" path="$3" seconds="${4:-$FNKC_LOCK_OPEN_SECONDS}" fd='' ids pid out ready='' kind='' rc=0
  LOCK_OPEN_FD=''
  if ((euid != 0)); then
    exec {fd}<"$path" || die "cannot open lock file $path"
    LOCK_OPEN_FD="$fd"
    return 0
  fi
  ids="$(_lock_owner "$dir")" || exit 1
  # The helper closes the descriptors of locks already held first, so it never keeps one of them. It reports
  # "ready" once fd 3 is open, then sleeps (at most a minute) until it is killed below. A process substitution, not
  # coproc: the macOS bash that lint's syntax check runs cannot parse coproc. $! is its pid (bash 4.4+).
  exec {out}< <(
    for held in "${_FNKC_LOCK_FD[@]}"; do exec {held}<&-; done
    exec setpriv --euid="${ids%%:*}" --egid="${ids#*:}" --clear-groups -- \
      bash -p -c 'exec 3<"$1" || exit 1; printf "ready\n"; exec sleep 60' fnkc-lock-open "$path" </dev/null 2>/dev/null
  )
  pid="$!"
  read -r -t "$seconds" -u "$out" ready || rc=$?
  if [[ "$ready" == ready ]]; then
    # stat -L reads the inode behind the magic link without opening it, so a FIFO cannot block here.
    kind="$(stat -L -c '%F' -- "/proc/$pid/fd/3" 2>/dev/null)" || kind=''
    if [[ "$kind" == 'regular file' || "$kind" == 'regular empty file' ]]; then
      exec {fd}<"/proc/$pid/fd/3" || fd=''
    fi
  fi
  kill -KILL -- "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  exec {out}<&-
  # read's status above 128 is its timeout (a FIFO or a stalled open); otherwise the helper ended without opening.
  ((rc <= 128)) || die "cannot open lock file $path within $seconds s"
  [[ "$ready" == ready ]] || die "cannot open lock file $path"
  [[ -n "$kind" && "$kind" == regular* ]] || die "refusing lock file that is not a regular file: $path"
  [[ -n "$fd" ]] || die "cannot open lock file $path"
  LOCK_OPEN_FD="$fd"
}

# _lock_create <euid> <dir> <path>: make the empty lock file, mode 600, as the owner of the lock directory. As root
# (euid 0) the touch runs as that account (setpriv), so a symlink planted at <path> leads only where the account can
# write anyway; a directory owned by root is refused, it cannot be the gateway's.
_lock_create() {
  local euid="$1" dir="$2" path="$3" ids old_umask rc=0
  local as_owner=()
  if ((euid == 0)); then
    ids="$(_lock_owner "$dir")" || exit 1
    as_owner=(setpriv --reuid="${ids%%:*}" --regid="${ids#*:}" --clear-groups --)
  fi
  old_umask="$(umask)"
  umask 077
  "${as_owner[@]}" touch -- "$path" || rc=$?
  umask "$old_umask"
  ((rc == 0)) || die "cannot create lock file $path"
}

lock_acquire() {
  local msg=""
  if [[ "${1-}" == -m ]]; then
    msg="${2-}"
    shift 2 || die "lock_acquire: -m needs a message"
  fi
  local name="${1-}" timeout="${2:-$FNKC_LOCK_TIMEOUT}" rank held hrank
  rank="$(_lock_rank "$name")" || die "invalid lock name"
  is_match '[0-9]{1,6}(\.[0-9]{1,3})?' "$timeout" 16 || die "lock_acquire: invalid timeout for $name"
  for held in "${!_FNKC_LOCK_FD[@]}"; do
    hrank="$(_lock_rank "$held")"
    ((hrank < rank)) || die "lock order violation: $name while holding $held"
  done

  local dir="$FNKC_LOCK_DIR"
  [[ "$dir" == /* ]] || die "lock directory must be an absolute path: $dir"
  # Parents with the default mode, the lock directory itself private; another process may create it meanwhile. Root
  # never creates it: a root-owned directory would lock the gateway out (callers make it as the account first).
  if [[ ! -d "$dir" ]]; then
    ((EUID != 0)) || die "lock directory $dir is missing; it is made as the gateway account"
    mkdir -p -- "${dir%/*}" && { mkdir -m 700 -- "$dir" 2>/dev/null || [[ -d "$dir" ]]; } ||
      die "cannot create lock directory $dir"
  fi
  local path="$dir/$name.kernel"
  [[ ! -L "$path" ]] || die "refusing lock file that is a symlink: $path"
  [[ -e "$path" ]] || _lock_create "$EUID" "$dir" "$path"
  [[ -f "$path" && ! -L "$path" ]] || die "refusing lock file that is not a regular file: $path"

  # Read-only: the open neither creates nor truncates anything, even when a symlink is swapped in after the checks
  # above (flock needs no write access). Then the descriptor must be the regular file now at the path.
  local fd opened here
  _lock_open "$EUID" "$dir" "$path"
  fd="$LOCK_OPEN_FD"
  if ! opened="$(stat -L -c '%d:%i:%F' -- "/dev/fd/$fd")" || ! here="$(stat -c '%d:%i:%F' -- "$path")" ||
    [[ "$opened" != "$here" || "$opened" != *:regular* ]]; then
    exec {fd}>&-
    die "refusing lock file that changed while it was opened: $path"
  fi

  local rc=0
  flock -n "$fd" || rc=$?
  if ((rc == 1)); then
    # stderr itself, not log: on a host log goes to the journal, and the waiting user must see this.
    [[ -z "$msg" ]] || printf '%s: %s\n' "$FNKC_LOG_TAG" "$(_fnkc_oneline "$msg")" >&2
    rc=0
    flock -E "$FNKC_BUSY_STATUS" -w "$timeout" "$fd" || rc=$?
  fi
  if ((rc != 0)); then
    exec {fd}>&-
    # Status 75, and in a request serve's busy reply (see «Busy» above).
    ((rc != FNKC_BUSY_STATUS)) || refuse --code busy "operation is busy; timed out waiting for $path"
    die "cannot lock $path (flock status $rc)"
  fi
  _FNKC_LOCK_FD["$name"]="$fd"
}

lock_release() {
  local name="${1-}"
  is_lock_held "$name" || die "lock_release: $name is not held"
  local fd="${_FNKC_LOCK_FD[$name]}"
  unset '_FNKC_LOCK_FD[$name]'
  exec {fd}>&-
}

with_lock() {
  local opt=()
  if [[ "${1-}" == -m ]]; then
    opt=(-m "${2-}")
    shift 2 || die "with_lock: -m needs a message"
  fi
  local name="${1-}" timeout="${2-}"
  [[ "${3-}" == -- && $# -ge 4 ]] || die "usage: with_lock [-m <message>] <name> <timeout> -- <command...>"
  shift 3
  lock_acquire "${opt[@]}" "$name" "$timeout"
  # Under errexit a failing command ends the process here, and the kernel releases the lock; when the caller turned
  # errexit off (with_lock ... || ...), its status is kept and the lock released.
  local rc=0
  "$@"
  rc=$?
  lock_release "$name"
  return "$rc"
}
