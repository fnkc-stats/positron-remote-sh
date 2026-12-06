#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project [--account <name>] [--agent-config <file>] <user> <project> [--delete] [--lose-work]
#
# What deleting <user>'s <project> would lose, as the client's Delete shows it: the removal inspection
# (removal_inspect, as remove-check) under the project lock, then removalReport's Markdown on stdout. Works for a user
# who is already revoked. A running project, a recovery container, a restored archive, an object under the project's
# names that is not the user's, a busy lock or docker failing refuses (exit status 1); a running project is stopped
# first: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all <user>. If deletion fails, stderr lists what was already deleted.
#
# --delete then deletes the container, the volumes and the network without force, unless work is not on Gitea
# (exit status 1: ask the user to push it, or add --lose-work to delete it anyway). Changed from cli.ts: the deletion
# follows the inspection under the same project lock hold, so nothing can change between the report and the delete
# (positron-remote released the lock and compared fingerprints). Journalled as admin-remove-project (with --delete
# only: without it nothing changes).
# Ported from positron-remote src/cli.ts (admin remove-project), src/client/remove.ts removalReport, src/agent.ts
# removalCheck and remove.

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project [--account <name>] [--agent-config <file>] <user> <project> [--delete] [--lose-work]'
users_setup "$usage" 'delete lose-work' "$@"
((${#USERS_ARGS[@]} == 2)) || die "$usage"
user="${USERS_ARGS[0]}" project="${USERS_ARGS[1]}"
check_user "$user"
check_project "$project"
delete=0 lose=0
[[ "$USERS_FLAGS" != *" delete "* ]] || delete=1
[[ "$USERS_FLAGS" != *" lose-work "* ]] || lose=1
# shellcheck source=server/lib/offboard.sh
source "$FNKC_LIB/offboard.sh"

host="$(uname -n)"
dir=''
if ((delete)); then
  users_journal remove-project "$user"
  journal_set project "$project"
  dir="$_USERS_TMP"
fi

# inspect_and_delete: under the project lock. Refusals (removal.sh) die, and the exit handler (on_exit) ends the journal line.
inspect_and_delete() {
  local lost
  if ((delete)); then
    removal_inspect "$user" "$project" 1 "$dir"
  else
    removal_inspect "$user" "$project" 1
  fi
  offboard_report "$host" <<<"$REMOVAL_JSON"
  ((delete)) || return 0
  lost="$(offboard_lost <<<"$REMOVAL_JSON")"
  if [[ -n "$lost" ]]; then
    journal_set lostWork true
    if ((! lose)); then
      printf '%s: warning: not deleted: the work above is not on Gitea. Ask %s to push it (only they can, and only until sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-user), or add --lose-work to delete it anyway\n' \
        "$FNKC_LOG_TAG" "$user" >&2
      users_fail 'not deleted: work not on Gitea'
    fi
  else
    journal_set lostWork false
  fi
  removal_delete --warn-stderr
}
with_lock "$(project_lock "$user" "$project")" "$FNKC_LOCK_TIMEOUT" -- inspect_and_delete
((delete)) || exit 0

removed="$(
  IFS=,
  printf '%s' "${REMOVAL_REMOVED[*]}"
)"
journal_set removed "$removed"
journal_end ok
printf "Deleted %s's %s: %s\n" "$user" "$project" "${removed//,/, }"
