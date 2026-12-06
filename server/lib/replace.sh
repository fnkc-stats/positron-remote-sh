# shellcheck shell=bash disable=SC2034 # REPLACE_RECOVERY_ID is read by the caller
# replace.sh: the replacement of a project's stopped container and its recovery container (ported from
# positron-remote src/agent.ts startLocked and removePredecessor; reference/lifecycle.md «Project lifecycle»,
# «Upgrade and validation»). Only start uses it, under the project lock, after request.sh (warn).
#
#   source "$FNKC_LIB/replace.sh"
#
#   replace_recovery <user> <project>      the user's recovery container: sets REPLACE_RECOVERY_ID (empty when there
#                                          is none); anything else under the name is refused (own_object)
#   replace_rename <user> <project> <id> <name>
#                                          docker rename of the container ID to one of the project's container names
#   replace_restore <user> <project> <id>  for cleanup: the set-aside container <id> goes back under the project's
#                                          name if that name is free; never dies, only warns about what it could not do
#   replace_remove_predecessor <user> <project> <id>
#                                          remove the stopped container a ready replacement took over from; a failure
#                                          renames it to the stale name and only warns, never touches the replacement
#   replace_remove_stale <user> <project>  remove the user's stale container, if any (a failure only warns); anything
#                                          else under the name is refused (own_object)
#
# A replacement, as start runs it: the stopped container under the project's name is renamed to the recovery name
# (fnkcsh.recovery.<user>.<project>, outside the public names, labels kept), the new one is created under the project's
# name, and only once it passes readiness is the old one removed. Never with -f and never with volumes: the recovery
# container is stopped. Every call acts on inspected container IDs, never on names that could be moved meanwhile.
#
# A predecessor that cannot be removed once its replacement is ready moves on to the stale name
# (fnkcsh.stale.<user>.<project>): left under the recovery name, it would make the next start take the replacement,
# once stopped, for an unstarted one and bring the old container back (R81). The next start or deleting the project
# removes it; it is never started or renamed back.

[[ -n "${FNKC_REPLACE_LOADED:-}" ]] && return 0
FNKC_REPLACE_LOADED=1

# shellcheck source=server/lib/docker.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/docker.sh"

REPLACE_RECOVERY_ID=''
readonly _REPLACE_ID_RE='[0-9a-f]{64}'

replace_recovery() {
  local user="${1-}" project="${2-}" json id
  REPLACE_RECOVERY_ID=''
  json="$(own_object container "$user" "$project" "$(recovery_container "$user" "$project")")"
  [[ -n "$json" ]] || return 0
  id="$(jq -r '.[0].Id // "" | strings' <<<"$json")"
  is_match "$_REPLACE_ID_RE" "$id" 64 || die "cannot inspect container: unexpected ID from docker"
  REPLACE_RECOVERY_ID="$id"
}

replace_rename() {
  local user="${1-}" project="${2-}" id="${3-}" name="${4-}"
  is_match "$_REPLACE_ID_RE" "$id" 64 || die "replace_rename: invalid container id"
  is_project_object_name container "$user" "$project" "$name" ||
    die "replace_rename: $name is not a container name of this user's project"
  docker_ok -- rename -- "$id" "$name" >/dev/null
}

replace_restore() {
  local user="${1-}" project="${2-}" id="${3-}" name recovery
  is_match "$_REPLACE_ID_RE" "$id" 64 || return 0
  name="$(project_container "$user" "$project")" || return 0
  recovery="$(recovery_container "$user" "$project")" || return 0
  docker_capture -- container inspect -- "$name"
  if ((DOCKER_STATUS == 0)); then
    warn "the previous container stays as $recovery: $name is taken; the next start recovers it" || true
    return 0
  fi
  if ! _docker_only_missing; then
    warn "could not check $name ($(_docker_why)); the previous container stays as $recovery" || true
    return 0
  fi
  docker_capture -- rename -- "$id" "$name"
  ((DOCKER_STATUS == 0)) ||
    warn "could not rename $recovery back to $name ($(_docker_why)); the next start recovers it" || true
  return 0
}

replace_remove_predecessor() {
  local user="${1-}" project="${2-}" id="${3-}" recovery stale why
  is_match "$_REPLACE_ID_RE" "$id" 64 || die "replace_remove_predecessor: invalid container id"
  recovery="$(recovery_container "$user" "$project")"
  stale="$(stale_container "$user" "$project")"
  docker_capture -- rm -- "$id"
  ((DOCKER_STATUS != 0)) || return 0
  why="$(_docker_why)"
  # A lost acknowledgement of a removal that happened is no failure.
  docker_capture -- container inspect -- "$id"
  if ((DOCKER_STATUS != 0)) && _docker_only_missing; then return 0; fi
  docker_capture -- rename -- "$id" "$stale"
  if ((DOCKER_STATUS == 0)); then
    warn "could not remove the replaced container ($why); it stays stopped as $stale until the next start removes it"
    return 0
  fi
  # Still under the recovery name: the next start takes a stopped replacement for an unstarted one.
  why="could not remove the replaced container $recovery ($why), nor rename it to $stale ($(_docker_why))"
  warn "$why; ask the administrator to remove $recovery before the project is stopped"
}

replace_remove_stale() {
  local user="${1-}" project="${2-}" stale json id
  stale="$(stale_container "$user" "$project")"
  json="$(own_object container "$user" "$project" "$stale")"
  [[ -n "$json" ]] || return 0
  id="$(jq -r '.[0].Id // "" | strings' <<<"$json")"
  is_match "$_REPLACE_ID_RE" "$id" 64 || die "cannot inspect container: unexpected ID from docker"
  docker_capture -- rm -- "$id"
  ((DOCKER_STATUS != 0)) || return 0
  warn "could not remove the replaced container $stale ($(_docker_why)); the next start tries again"
}
