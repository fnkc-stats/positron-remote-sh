#!/usr/bin/env bash
# users.sh: gateway account setup and journal for admin commands, plus authorized_keys management (docs/spec.md
# «Admin commands», «Entry»; ported from positron-remote src/admin.ts).
#
#   source "$FNKC_LIB/users.sh"
#
#   users_account <name>          set USERS_ACCOUNT, USERS_UID, USERS_GID, USERS_HOME and USERS_AUTH
#   users_as_account <cmd...>     run a command as that account (setpriv when root; as itself when it is the account)
#   users_read_key <file | key>   the public key (first line of a regular file, else the argument), checked, in
#                                 USERS_KEY, USERS_KEY_TYPE, USERS_KEY_DATA
#   users_line <user>             the authorized_keys line for USERS_KEY_TYPE/DATA
#   users_list                    the users with a marked line in USERS_AUTH, one per line
#   users_write_without <user> [line]   rewrite USERS_AUTH without <user>'s line, plus [line]; atomic
#   users_fingerprint <key>       SHA256:<base64> of the key blob (journal.ts keyFingerprint), or nothing
#   users_admin_by                $SUDO_USER when it is a plausible login name, else nothing
#   users_setup [--defer-lock] [--require-args <count>] <usage> <flags> <args...>
#                                 parse options, then load the account, settings, locks and journal
#   users_lock_dir                ensure the configured lock directory exists, creating it as the account
#   users_journal <command> [user]   start the admin journal line (command=admin-<command>, by=$SUDO_USER); a
#                                 command that dies before journal_end still logs result=error
#   users_fail <message>          end the journal line with the error and die with it
#
# Trust: the account's home and ~/.ssh belong to the gateway account, which runs every user's requests. Root never
# opens, creates or renames anything there itself: every step on those paths runs as the account (setpriv), so a
# symlink or a swapped temp file planted there gives nobody more than the account already has. Lines in
# authorized_keys that are not ours (no marker) are kept unchanged.

# shellcheck shell=bash
[[ -n "${FNKC_USERS_LOADED:-}" ]] && return 0
FNKC_USERS_LOADED=1

# shellcheck source=server/lib/names.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/names.sh"
# shellcheck source=server/lib/grammar.sh
source "$FNKC_LIB/grammar.sh"

# The forced command (docs/spec.md «Entry»): a fixed path, so an upgrade (a new `current`) needs no new keys.
readonly USERS_PROGRAM=/opt/fnkc-ctl-sh/fnkc-ctl
readonly USERS_MARK=fnkc-ctl-sh:
readonly USERS_DEFAULT_KEYS_DIR=/etc/fnkc-ctl-sh/keys
USERS_ACCOUNT='' USERS_UID='' USERS_GID='' USERS_HOME='' USERS_AUTH=''
USERS_KEY='' USERS_KEY_TYPE='' USERS_KEY_DATA=''

users_account() {
  local account="${1-}" entry name uid gid home
  require_match "account name" '[a-z_][a-z0-9_-]{0,31}' "$account" 32
  entry="$(getent passwd -- "$account")" || die "no user account '$account' on this machine (see server/install.sh)"
  IFS=: read -r name _ uid gid _ home _ <<<"$entry"
  [[ "$name" == "$account" ]] || die "no user account '$account' on this machine (see server/install.sh)"
  is_uint "$uid" && is_uint "$gid" || die "account $account: unexpected passwd entry"
  ((uid != 0)) || die "account $account is root: the gateway account must be an ordinary user"
  is_match '/[A-Za-z0-9._/-]*' "$home" 4096 || die "account $account has no plain absolute home directory"
  USERS_ACCOUNT="$account" USERS_UID="$uid" USERS_GID="$gid" USERS_HOME="$home" USERS_AUTH="$home/.ssh/authorized_keys"
}

users_as_account() {
  [[ -n "$USERS_UID" ]] || die "users_as_account: no account"
  if ((EUID == 0)); then
    setpriv --reuid="$USERS_UID" --regid="$USERS_GID" --clear-groups -- "$@"
  elif ((EUID == USERS_UID)); then
    "$@"
  else
    die "admin commands require root"
  fi
}

users_read_key() {
  local arg="${1-}" key
  if [[ -f "$arg" ]]; then
    key="$(head -c 16385 -- "$arg")" || die "cannot read $arg"
    key="${key%%$'\n'*}"
    key="${key%$'\r'}"
  else
    key="$arg"
  fi
  key="${key#"${key%%[![:space:]]*}"}"
  key="${key%"${key##*[![:space:]]}"}"
  grammar_value sshkey "$key" || die "$GRAMMAR_ERROR"
  # shellcheck disable=SC2034 # read by the scripts that source this file
  USERS_KEY="$key"
  read -r USERS_KEY_TYPE USERS_KEY_DATA _ <<<"$key"
}

users_line() {
  check_user "${1-}"
  [[ -n "$USERS_KEY_TYPE" && -n "$USERS_KEY_DATA" ]] || die "users_line: no key"
  printf 'command="%s serve --user %s",restrict %s %s %s%s\n' \
    "$USERS_PROGRAM" "$1" "$USERS_KEY_TYPE" "$USERS_KEY_DATA" "$USERS_MARK" "$1"
}

# _users_text: the current authorized_keys, read as the account; empty when it does not exist yet.
_users_text() {
  users_as_account test -e "$USERS_AUTH" || return 0
  users_as_account cat -- "$USERS_AUTH" || die "cannot read $USERS_AUTH"
}

# _users_owner <line>: the user a marked line belongs to, or fail.
_users_owner() {
  local line="${1%"${1##*[![:space:]]}"}" user
  [[ "$line" == *" $USERS_MARK"* ]] || return 1
  user="${line##*" $USERS_MARK"}"
  is_user "$user" || return 1
  printf '%s\n' "$user"
}

users_list() {
  local text line
  text="$(_users_text)"
  while IFS= read -r line; do
    _users_owner "$line" || true
  done <<<"$text"
}

users_write_without() {
  local user="${1-}" add="${2-}" text line owner dir tmp
  check_user "$user"
  text="$(_users_text)"
  local -a keep=()
  while IFS= read -r line; do
    [[ -n "${line//[[:space:]]/}" ]] || continue
    owner="$(_users_owner "$line")" || owner=''
    [[ "$owner" == "$user" ]] || keep+=("$line")
  done <<<"$text"
  [[ -z "$add" ]] || keep+=("$add")
  dir="${USERS_AUTH%/*}"
  users_as_account mkdir -p -m 700 -- "$dir" || die "cannot create $dir"
  tmp="$(users_as_account mktemp -- "$USERS_AUTH.XXXXXX")" || die "cannot create a temporary file in $dir"
  # sshd ignores the file unless it belongs to the account and nobody else can write it: mktemp makes it 600.
  if ((${#keep[@]})); then
    printf '%s\n' "${keep[@]}" | users_as_account tee -- "$tmp" >/dev/null || die "cannot write $tmp"
  fi
  users_as_account chmod 600 -- "$tmp" && users_as_account mv -f -T -- "$tmp" "$USERS_AUTH" || {
    users_as_account rm -f -- "$tmp" || true
    die "cannot replace $USERS_AUTH"
  }
}

users_fingerprint() {
  local blob hex out='' i
  read -r _ blob _ <<<"${1-}"
  [[ -n "$blob" ]] || return 0
  hex="$(printf '%s' "$blob" | base64 -d 2>/dev/null | sha256sum)" || return 0
  hex="${hex%% *}"
  [[ "$hex" =~ ^[0-9a-f]{64}$ ]] || return 0
  for ((i = 0; i < 64; i += 2)); do out+="\\x${hex:i:2}"; done
  out="$(printf '%b' "$out" | base64 -w 0)"
  printf 'SHA256:%s\n' "${out%%=*}"
}

users_admin_by() {
  local by="${SUDO_USER-}"
  ! is_match '[A-Za-z0-9_][A-Za-z0-9_.@-]{0,63}' "$by" 64 || printf '%s\n' "$by"
}

# --defer-lock leaves directory creation to the caller. --require-args checks operand count before account lookup.
# The command accepts --account, --agent-config, and boolean --<flag> words from <flags> (space-separated).
# Sets USERS_ARGS, USERS_FLAGS (space-padded), the account, CFG_* settings, USERS_KEYS_DIR and FNKC_LOCK_DIR.
users_setup() {
  local defer_lock=false required_args=''
  if [[ "$1" == --defer-lock ]]; then
    defer_lock=true
    shift
  fi
  if [[ "$1" == --require-args ]]; then
    required_args="$2"
    shift 2
  fi
  local usage="$1" flags=" $2 " account=fnkcsh file=''
  shift 2
  USERS_ARGS=() USERS_FLAGS=' '
  while (($#)); do
    case "$1" in
      --account | --agent-config)
        (($# >= 2)) || die "$usage"
        if [[ "$1" == --account ]]; then account="$2"; else file="$2"; fi
        shift 2
        ;;
      --)
        shift
        USERS_ARGS+=("$@")
        break
        ;;
      -*)
        [[ "$1" == --?* && "$flags" == *" ${1#--} "* ]] || die "$usage"
        USERS_FLAGS+="${1#--} "
        shift
        ;;
      *)
        USERS_ARGS+=("$1")
        shift
        ;;
    esac
  done
  [[ -z "$required_args" ]] || ((${#USERS_ARGS[@]} == required_args)) || die "$usage"
  users_account "$account"
  # shellcheck source=server/lib/config.sh
  source "$FNKC_LIB/config.sh"
  config_require "$file" "$USERS_HOME"
  # shellcheck disable=SC2034 # read by the scripts that source this file
  USERS_KEYS_DIR="${CFG_KEYS_DIR:-$USERS_DEFAULT_KEYS_DIR}"
  FNKC_LOCK_DIR="$CFG_LOCK_DIR"
  [[ "$defer_lock" == true ]] || users_lock_dir
  # shellcheck source=server/lib/lock.sh
  source "$FNKC_LIB/lock.sh"
  # shellcheck source=server/lib/journal.sh
  source "$FNKC_LIB/journal.sh"
  if [[ -z "${FNKC_VERSION-}" && -f "$FNKC_LIB/../VERSION" ]]; then
    FNKC_VERSION="$(head -c 64 -- "$FNKC_LIB/../VERSION")"
    is_match '[0-9A-Za-z][0-9A-Za-z.+-]*' "$FNKC_VERSION" 64 || FNKC_VERSION=0.0.0-unknown
  fi
}

users_lock_dir() {
  # The lock directory belongs to the account: created by root, the gateway could not take its locks.
  [[ -d "$FNKC_LOCK_DIR" ]] || users_as_account mkdir -p -m 700 -- "$FNKC_LOCK_DIR" ||
    die "cannot create lock directory $FNKC_LOCK_DIR as $USERS_ACCOUNT"
}

_USERS_TMP=''
_users_cleanup() {
  # A die on the way (bad key file, docker, lock busy) still leaves its journal line.
  [[ -z "${_FNKC_JOURNAL_DIR-}" ]] || journal_end error '' "failed (exit status $ON_EXIT_STATUS)"
  [[ -z "$_USERS_TMP" ]] || rm -rf -- "$_USERS_TMP"
}

# users_journal <command> [user]: start the journal line of an admin command (journal.sh) in a private directory.
users_journal() {
  _USERS_TMP="$(mktemp -d)" || die "cannot create a temporary directory"
  on_exit _users_cleanup
  journal_begin "$_USERS_TMP"
  journal_set user "${2-}" command "admin-$1" by "$(users_admin_by)"
}

# users_fail <message>: end the journal line with the error, then die with it.
users_fail() {
  journal_end error '' "$*"
  die "$@"
}
