#!/usr/bin/env bash
# remove <project> <fingerprint>: delete the project's container, volumes and network if the project is still as the
# fingerprint from remove-check says (docs/spec.md «Requests», «Removal»; src/agent.ts remove). Result:
#
#   {"removed": ["<container>", "<volume>", ..., "<network>"]}
#
# Under the project lock, the project is inspected again exactly as remove-check did (server/lib/removal.sh) and its
# fingerprint recomputed: a project opened, changed or grown a recovery container since is refused, so nothing is lost
# that the user did not see. Deletion is without force: Docker refuses a running container and a volume any container
# still uses. The container and network are removed by their inspected IDs, volumes by name (a volume's ID).
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
source "$FNKC_LIB/removal.sh"

project="$1"
fingerprint="$2"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"
removal_inspect "$FNKC_USER" "$project" 0
current="$(jq -r '.fingerprint' <<<"$REMOVAL_JSON")"
[[ "$current" == "$fingerprint" ]] ||
  fail "$project changed since it was checked: check it again before deleting"

removed=()
# remove_object <name in the reply> -- <docker args...>: one deletion. A failure ends the request with Docker's
# error; what was deleted before it is logged.
remove_object() {
  local shown="$1" why
  shift 2
  docker_capture -- "$@"
  ((DOCKER_STATUS != 0)) || {
    removed+=("$shown")
    return 0
  }
  why="${DOCKER_ERR%"${DOCKER_ERR##*[![:space:]]}"}"
  ((DOCKER_STATUS != 124)) || why='operation timed out'
  log warning "Deleting $project stopped at $shown; deleted before: ${removed[*]:-nothing}"
  fail "cannot delete $shown: ${why:-exit code $DOCKER_STATUS}"
}

container="$(jq -r '.container // ""' <<<"$REMOVAL_JSON")"
[[ -z "$container" ]] || remove_object "$container" -- rm -- "$REMOVAL_CONTAINER_ID"
names="$(jq -r '.volumes[].name' <<<"$REMOVAL_JSON")"
volumes=()
[[ -z "$names" ]] || mapfile -t volumes <<<"$names"
for v in "${volumes[@]}"; do
  remove_object "$v" -- volume rm -- "$v"
done
network="$(jq -r '.network // ""' <<<"$REMOVAL_JSON")"
[[ -z "$network" ]] || remove_object "$network" -- network rm -- "$REMOVAL_NETWORK_ID"

log info "Deleted $project: ${removed[*]:-nothing}"
jq -cn '{removed: $ARGS.positional}' --args "${removed[@]}"
