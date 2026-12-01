#!/usr/bin/env bash
# fnkc-ctl admin remove-user [--account <name>] [--agent-config <file>] <name> [--lose-work]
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
# lock, so none starts after the revocation. Volumes are kept. Journalled as admin-remove-user.
# Ported from positron-remote src/admin.ts removeUser, src/cli.ts (admin remove-user), src/offboard.ts and
# src/agent.ts stopAll.

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"

readonly STOP_SECONDS=90
usage='usage: fnkc-ctl admin remove-user [--account <name>] [--agent-config <file>] <name> [--lose-work]'
users_setup "$usage" lose-work "$@"
((${#USERS_ARGS[@]} == 1)) || die "$usage"
user="${USERS_ARGS[0]}"
check_user "$user"
# shellcheck source=server/lib/offboard.sh
source "$FNKC_LIB/offboard.sh"

joined() {
  local IFS=,
  printf '%s' "$*"
}

users_journal remove-user "$user"
key_file="$USERS_KEYS_DIR/$user.pub"
if [[ -f "$key_file" ]]; then
  journal_set key "$(users_fingerprint "$(head -c 16385 -- "$key_file" | head -n 1)")"
fi
checked=0
if [[ "$USERS_FLAGS" == *" lose-work "* ]]; then
  journal_set lostWork true
  printf '%s: warning: --lose-work: revoking without checking %s'\''s projects for work not on Gitea; see it later: fnkc-ctl admin remove-project %s <project>\n' \
    "$FNKC_LOG_TAG" "$user" "$user" >&2
else
  listed="$(users_list)"
  if [[ -f "$key_file" || $'\n'"$listed"$'\n' == *$'\n'"$user"$'\n'* ]]; then checked=1; fi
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
    printf 'Details: fnkc-ctl admin remove-project %s <project>\n' "$user"
    how=''
    [[ "$report" != *'is running: stop it first'* ]] ||
      how=" and stop the running projects (or stop them: fnkc-ctl admin stop-all $user)"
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
  rm -f -- "$key_file" || users_fail "cannot remove $key_file"
  ((had)) || printf '%s had no key in %s\n' "$user" "$USERS_AUTH" >&2
}
with_lock host "$FNKC_LOCK_TIMEOUT" -- revoke

# stop_one <project>: stop the project's container if it is still the user's and runs; prints "stopped" if it did.
stop_one() {
  local name json
  name="$(project_container "$user" "$1")"
  json="$(own_object container "$user" "$1" "$name")"
  [[ -n "$json" ]] || return 0
  [[ "$(jq -r '.[0].State.Running' <<<"$json")" == true ]] || return 0
  docker_ok -t $((STOP_SECONDS + 30)) -- stop --time "$STOP_SECONDS" -- "$name" >/dev/null
  printf 'stopped\n'
}

containers="$(find_owned container "$user")"
projects="$(jq -r --arg p "$LABEL_PROJECT" \
  '.[] | select(.State.Running == true) | .Config.Labels[$p] // empty' <<<"$containers")"
mapfile -t running <<<"$projects"
stopped=() failed=()
for project in "${running[@]}"; do
  is_project "$project" || continue
  # In the background, not in "$(...) || ...": errexit stays on in there, and one failure does not end the loop.
  errf="$_USERS_TMP/stop-err" outf="$_USERS_TMP/stop-out" rc=0
  (with_lock "project-$user-$project" "$FNKC_LOCK_TIMEOUT" -- stop_one "$project") >"$outf" 2>"$errf" &
  wait "$!" || rc=$?
  if ((rc == 0)); then
    [[ "$(<"$outf")" != stopped ]] || stopped+=("$project")
  else
    why="$(head -n 1 -- "$errf")"
    failed+=("$project: ${why#"$FNKC_LOG_TAG: "}")
  fi
done

journal_set stopped "$(joined "${stopped[@]}")" failed "$(joined "${failed[@]}")"
((${#stopped[@]} == 0)) || printf 'stopped: %s\n' "$(joined "${stopped[@]}")"
# The check refused running projects, so these were opened after it: their work since then is not checked.
if ((checked && ${#stopped[@]})); then
  printf '%s: warning: opened after the check: %s; see what is not on Gitea: fnkc-ctl admin remove-project %s <project>\n' \
    "$FNKC_LOG_TAG" "$(joined "${stopped[@]}")" "$user" >&2
fi
if ((${#failed[@]})); then
  for f in "${failed[@]}"; do printf '%s: warning: could not stop %s\n' "$FNKC_LOG_TAG" "$f" >&2; done
  users_fail "$user is revoked, but ${#failed[@]} container(s) still run: stop them with docker stop after inspection"
fi
journal_end ok
printf '%s revoked; containers stopped, volumes kept for you to decide\n' "$user"
