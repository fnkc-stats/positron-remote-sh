#!/usr/bin/env bash
# fnkc-ctl admin remove-user [--account <name>] [--agent-config <file>] <name> --lose-work
#
# Revokes <name>: under lock `host`, removes the authorized_keys line and <keysDir>/<name>.pub (from then on every
# request of <name> fails, also on an open connection: serve rechecks the key), then stops each of <name>'s running
# projects under its project lock, as a stop of their own would. Volumes are kept. Journalled as admin-remove-user.
#
# The check that no project has work not on Gitea comes with R19 (src/offboard.ts); until then remove-user revokes
# only with --lose-work, which skips that check in positron-remote as well, and refuses without it.
# Ported from positron-remote src/admin.ts removeUser, src/cli.ts (admin remove-user) and src/agent.ts stopAll.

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

users_journal remove-user "$user"
key_file="$USERS_KEYS_DIR/$user.pub"
if [[ -f "$key_file" ]]; then
  journal_set key "$(users_fingerprint "$(head -c 16385 -- "$key_file" | head -n 1)")"
fi
if [[ "$USERS_FLAGS" != *" lose-work "* ]]; then
  users_fail "not revoked: this release cannot check $user's projects for work not on Gitea yet; add --lose-work to revoke without the check"
fi
journal_set lostWork true
printf '%s: warning: --lose-work: revoking without checking %s'\''s projects for work not on Gitea; see it later: fnkc-ctl admin remove-project %s <project>\n' \
  "$FNKC_LOG_TAG" "$user" "$user" >&2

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

joined() {
  local IFS=,
  printf '%s' "$*"
}
journal_set stopped "$(joined "${stopped[@]}")" failed "$(joined "${failed[@]}")"
((${#stopped[@]} == 0)) || printf 'stopped: %s\n' "$(joined "${stopped[@]}")"
if ((${#failed[@]})); then
  for f in "${failed[@]}"; do printf '%s: warning: could not stop %s\n' "$FNKC_LOG_TAG" "$f" >&2; done
  users_fail "$user is revoked, but ${#failed[@]} container(s) still run: stop them with docker stop after inspection"
fi
journal_end ok
printf '%s revoked; containers stopped, volumes kept for you to decide\n' "$user"
