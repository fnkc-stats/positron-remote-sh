#!/usr/bin/env bash
# remove-check <project>: what deleting the stopped project would lose (docs/spec.md «Requests», «Removal»;
# src/agent.ts removalCheck, inspectRemoval). RemovalCheck of src/protocol.ts:
#
#   {"project": "<project>", "container": "<name>"?, "volumes": [{"name", "kib"?, "holds"}], "network": "<name>"?,
#    "git": {...}?, "outside": ["<entry of the home outside the project>", ...], "fingerprint": "<64 hex>"}
#
# Read-only and without the host lock, under the project lock (a start or a remove of the project waits). The
# volumes are read by positron-remote's REMOVAL_SCRIPT in a read helper without network (server/lib/removal.sh). A
# running project, a recovery container, a restored-archive volume or an object under the project's names that is
# not the user's is refused. `remove <project> <fingerprint>` deletes only what this answer described.
# fnkc-capabilities: content-removal-v1
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
source "$FNKC_LIB/removal.sh"

project="$1"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"
removal_inspect "$FNKC_USER" "$project" 1
printf '%s\n' "$REMOVAL_JSON"
