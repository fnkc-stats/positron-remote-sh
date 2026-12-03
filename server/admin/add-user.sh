#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin add-user [--account <name>] [--agent-config <file>] <name> <public key file | "ssh-ed25519 AAAA...">
#
# Lets <name> use the gateway: writes <keysDir>/<name>.pub (the key serve rechecks on every request) and the
# account's authorized_keys line with the forced command (docs/spec.md «Entry»), replacing a line <name> already
# has; both atomically, under lock `host`. Journalled as admin-add-user with the key's fingerprint.
# Ported from positron-remote src/admin.ts addUser and src/cli.ts (admin add-user).

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin add-user [--account <name>] [--agent-config <file>] <name> <public key file | "ssh-ed25519 AAAA...">'
users_setup "$usage" '' "$@"
((${#USERS_ARGS[@]} == 2)) || die "$usage"
user="${USERS_ARGS[0]}"
check_user "$user"
users_read_key "${USERS_ARGS[1]}"
line="$(users_line "$user")"

users_journal add-user "$user"
journal_set key "$(users_fingerprint "$USERS_KEY")"

write_key() {
  local tmp problem replacing=false
  if ((EUID == 0)); then
    problem="$(config_check_keys_dir "$USERS_KEYS_DIR" create)" || users_fail "$problem"
  else
    # The dispatcher requires root. Direct calls as the gateway account are used by the unprivileged tests.
    [[ -d "$USERS_KEYS_DIR" ]] || (umask 022 && mkdir -p -- "$USERS_KEYS_DIR") || users_fail "cannot create $USERS_KEYS_DIR"
  fi
  if [[ -e "$USERS_KEYS_DIR/$user.pub" || -L "$USERS_KEYS_DIR/$user.pub" ]]; then
    replacing=true
  fi
  tmp="$(mktemp -- "$USERS_KEYS_DIR/.$user.pub.XXXXXX")" || users_fail "cannot write in $USERS_KEYS_DIR"
  if ! { printf '%s\n' "$USERS_KEY" >"$tmp" && chmod 644 -- "$tmp" && mv -f -T -- "$tmp" "$USERS_KEYS_DIR/$user.pub"; }; then
    rm -f -- "$tmp"
    users_fail "cannot write $USERS_KEYS_DIR/$user.pub"
  fi
  users_write_without "$user" "$line"
  if [[ "$replacing" == true ]]; then
    printf 'Replaced the existing public key for %s\n' "$user" >&2
  fi
}

with_lock host "$FNKC_LOCK_TIMEOUT" -- write_key
journal_end ok
printf '%s may now start containers here (%s)\n' "$user" "$USERS_AUTH"
