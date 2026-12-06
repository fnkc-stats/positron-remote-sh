#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-user [--account <name>] [--agent-config <file>] <name> [--lose-work]
#
# First the offboarding check (server/lib/offboard.sh): each of <name>'s projects is inspected under its project
# lock, as admin remove-project would; work not on Gitea, or a project that could not be inspected (running, a
# recovery container, a restored archive, a busy lock, docker failing), refuses: the projects are listed, nothing
# changes, exit status 1. --lose-work skips the check (an urgent revocation never waits for it), and so does a run for
# a user who is already revoked (no line, no key file: a run after a failed stop only stops).
#
# Then it revokes <name>: under lock `host`, removes the authorized_keys line and <keysDir>/<name>.pub (from then on
# every request of <name> fails, also on an open connection: serve rechecks the key), then stops each of <name>'s
# running projects under its project lock, as a stop of their own would. The check refused running projects, so one
# stopped here was opened after the check ("opened after the check"); a start checks the key again under the host
# lock, so none starts after the revocation. Volumes are kept. Journalled as admin-remove-user. Last, each of
# <name>'s remaining projects is listed with its state and volumes (server/lib/status.sh; later: admin projects).
# keysDir is checked first, as add-user and check-config check it (config_check_keys_dir): when it is unsafe for root
# (not root-owned, writable by group or others, a symbolic link on the way), nothing in it is read or removed. The
# revocation still goes as far as it safely can: the authorized_keys line goes (it lives in the account's home and is
# written as the account), the running projects stop, then it fails: the key file is left, so a connection still open
# passes serve's key recheck until keysDir is fixed and this is run again.
# Ported from positron-remote src/admin.ts removeUser, src/cli.ts (admin remove-user), src/offboard.ts and
# src/agent.ts stopAll.

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-user [--account <name>] [--agent-config <file>] <name> [--lose-work]'
users_setup "$usage" lose-work "$@"
((${#USERS_ARGS[@]} == 1)) || die "$usage"
user="${USERS_ARGS[0]}"
check_user "$user"
# shellcheck source=server/lib/offboard.sh
source "$FNKC_LIB/offboard.sh"
# shellcheck source=server/lib/stop.sh
source "$FNKC_LIB/stop.sh"
# shellcheck source=server/lib/status.sh
source "$FNKC_LIB/status.sh"

joined() {
  local IFS=,
  printf '%s' "$*"
}

users_journal remove-user "$user"
key_file="$USERS_KEYS_DIR/$user.pub"
# Root only: the gateway account (the unprivileged tests) gains nothing from the check; FNKC_USERS_TEST_KEYS_CHECK=1
# (tests only, dropped by the dispatcher's sudo) runs it there too.
keys_problem=''
if ((EUID == 0)) || [[ "${FNKC_USERS_TEST_KEYS_CHECK-}" == 1 ]]; then
  keys_problem="$(config_check_keys_dir "$USERS_KEYS_DIR")" || [[ -n "$keys_problem" ]] ||
    keys_problem="keysDir: $USERS_KEYS_DIR is not safe"
fi
if [[ -n "$keys_problem" ]]; then
  journal_set keysDir unsafe
  printf '%s: warning: %s; %s will not be read or removed\n' "$FNKC_LOG_TAG" "$keys_problem" "$key_file" >&2
elif [[ -f "$key_file" ]]; then
  journal_set key "$(users_fingerprint "$(head -c 16385 -- "$key_file" | head -n 1)")"
fi
checked=0
if [[ "$USERS_FLAGS" == *" lose-work "* ]]; then
  journal_set lostWork true
  printf '%s: warning: --lose-work: revoking without checking %s'\''s projects for work not on Gitea; see it later: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project %s <project>\n' \
    "$FNKC_LOG_TAG" "$user" "$user" >&2
else
  listed="$(users_list)"
  # With keysDir unsafe the key file cannot be looked at: check as if it were there.
  if [[ -n "$keys_problem" || -f "$key_file" || $'\n'"$listed"$'\n' == *$'\n'"$user"$'\n'* ]]; then checked=1; fi
fi
if ((checked)); then
  listing="$(offboard_projects "$user")"
  mapfile -t inspected <<<"$listing"
  [[ -n "${inspected[0]-}" ]] || inspected=()
  report="$(offboard_check "$user" "$_USERS_TMP" "${inspected[@]}")"
  unverified=()
  [[ -z "$report" ]] || mapfile -t unverified <<<"$report"
  journal_set unverified "$(joined "${unverified[@]%%: *}")"
  if ((${#unverified[@]})); then
    printf "%s's work that is not on Gitea, or could not be checked:\n" "$user"
    printf '  %s\n' "${unverified[@]}"
    printf 'Details: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project %s <project>\n' "$user"
    how=''
    [[ "$report" != *'is running: stop it first'* ]] ||
      how=" and stop the running projects (or stop them: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all $user)"
    printf '%s: warning: not revoked: ask %s to push the work to Gitea%s, then run this again; or add --lose-work to revoke at once, without the check\n' \
      "$FNKC_LOG_TAG" "$user" "$how" >&2
    users_fail 'not revoked: work not on Gitea or not checked'
  fi
fi

revoke() {
  local had=0 u list
  list="$(users_list)"
  while IFS= read -r u; do
    [[ "$u" != "$user" ]] || had=1
  done <<<"$list"
  users_write_without "$user"
  [[ -n "$keys_problem" ]] || rm -f -- "$key_file" || users_fail "cannot remove $key_file"
  ((had)) || printf '%s had no key in %s\n' "$user" "$USERS_AUTH" >&2
}
with_lock host "$FNKC_LOCK_TIMEOUT" -- revoke

# Each running project stops under its project lock, as a stop of the user's own would (server/lib/stop.sh).
stop_all "$user" "$_USERS_TMP"
stopped=("${STOP_STOPPED[@]}") failed=("${STOP_FAILED[@]}")

journal_set stopped "$(joined "${stopped[@]}")" failed "$(joined "${failed[@]}")"
((${#stopped[@]} == 0)) || printf 'stopped: %s\n' "$(joined "${stopped[@]}")"
# The check refused running projects, so these were opened after it: their work since then is not checked.
if ((checked && ${#stopped[@]})); then
  printf '%s: warning: opened after the check: %s; see what is not on Gitea: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project %s <project>\n' \
    "$FNKC_LOG_TAG" "$(joined "${stopped[@]}")" "$user" >&2
fi
if ((${#failed[@]})); then
  for f in "${failed[@]}"; do printf '%s: warning: could not stop %s\n' "$FNKC_LOG_TAG" "$f" >&2; done
  users_fail "$user is revoked, but ${#failed[@]} container(s) still run: stop them with docker stop after inspection"
fi
if [[ -n "$keys_problem" ]]; then
  users_fail "$user's authorized_keys line is removed and the running projects are stopped, but $key_file is not: an open connection still passes the key recheck; fix keysDir (sudo /opt/fnkc-ctl-sh/fnkc-ctl admin check-config), then run this again"
fi
journal_end ok
printf '%s revoked; containers stopped, volumes kept for you to decide\n' "$user"

# What is left of the user, as admin projects shows it. The revocation is done: a failure here is a warning. A
# background job waited for, so errexit holds inside it (never "( ... ) || ...").
status_read "$_USERS_TMP" 0 brief >"$_USERS_TMP/left.json" &
rc=0
wait "$!" || rc=$?
if ((rc == 0)); then
  left="$(jq -r --arg u "$user" '.projects[] | select(.user == $u)
    | "  \(.project): \(.state); volumes \(.volumes | map(.name) | join(", ") | if . == "" then "none" else . end)"' \
    "$_USERS_TMP/left.json")"
  if [[ -n "$left" ]]; then
    printf '%s\n' "$left"
    printf 'See what deleting one would lose: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project %s <project>\n' "$user"
  fi
else
  printf '%s: warning: could not list what is left of %s; see sudo /opt/fnkc-ctl-sh/fnkc-ctl admin projects %s\n' \
    "$FNKC_LOG_TAG" "$user" "$user" >&2
fi
