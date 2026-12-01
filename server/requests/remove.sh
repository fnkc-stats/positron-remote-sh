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

removal_delete

log info "Deleted $project: ${REMOVAL_REMOVED[*]:-nothing}"
jq -cn '{removed: $ARGS.positional}' --args "${REMOVAL_REMOVED[@]}"
