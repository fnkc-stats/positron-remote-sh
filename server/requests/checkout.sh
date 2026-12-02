#!/usr/bin/env bash
# checkout <project>: the project on this host as Open needs it before choosing an image (docs/spec.md «Requests»,
# «Lifecycle»; src/agent.ts checkout, trustedEnvironmentImage). CheckoutState of src/protocol.ts:
#
#   {"container": {"repository": "<its fnkcsh.repository label>"?, "running": true|false}?,
#    "checkout": "none"|"present"|"unknown", "repository"?, "revision"?, "image"?, "reason"?}
#
# none: no checkout yet (no volume, an empty one, or an initialization not ready); present: repository, revision and
# the image its container.json pins; unknown: it could not be read, `reason` says why (the start then decides).
#
# Read-only: nothing is pulled, created or started. The checkout is read (server/lib/checkout.sh) with an image this
# host already has, never the proposed one, and only one accepted under the active policy (provenance.sh): the image
# ID of the project's container (or of its recovery container) when it carries the current verified-image mark (always
# without requireProvenance), else the newest environment image whose pin this host trusts and, with
# requireProvenance, has verified (images.sh images_trusted_environment); with none, a project without a volume has no
# checkout and one with a volume is unknown. The read waits at most 5 s for the project lock (a removal must not run
# between the volume check and the mount; a long start is not waited for); a busy lock is unknown too. A container under the project's names that is not the user's is refused (an error).
# fnkc-capabilities: checkout-query-v1
source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/config.sh
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
# agent.json lockDir; read by lock.sh when it is sourced below.
# shellcheck disable=SC2034
FNKC_LOCK_DIR="$CFG_LOCK_DIR"
# shellcheck source=server/lib/lock.sh
source "$FNKC_LIB/lock.sh"
# shellcheck source=server/lib/checkout.sh
source "$FNKC_LIB/checkout.sh"

readonly CHECKOUT_LOCK_SECONDS=5

# attempt <out file> <command...>: run the command in a background job, its stdout to the file. On failure
# ATTEMPT_ERROR is its last stderr line without the log tag, else empty: a refusal in there dies (FNKC_REFUSE_DIES)
# instead of answering for the whole request. Returns 0: call it as a plain command, never as a condition (errexit
# would be off inside the job too).
attempt() {
  local out="$1" errf="$FNKC_REQ_DIR/checkout-attempt" rc=0
  shift
  ATTEMPT_ERROR=''
  (
    # shellcheck disable=SC2034 # read by refuse (request.sh)
    FNKC_REFUSE_DIES=1
    "$@"
  ) 2>"$errf" >"$out" &
  wait "$!" || rc=$?
  ((rc != 0)) || return 0
  ATTEMPT_ERROR="$(tail -n 1 -- "$errf")"
  ATTEMPT_ERROR="${ATTEMPT_ERROR#"$FNKC_LOG_TAG: "}"
  [[ -n "$ATTEMPT_ERROR" ]] || ATTEMPT_ERROR="checkout: failed (status $rc)"
}

# project_container_json: the inspect array of the project's container, else of its recovery container, else nothing.
project_container_json() {
  local json
  json="$(own_object container "$FNKC_USER" "$project" "$(project_container "$FNKC_USER" "$project")")"
  [[ -n "$json" ]] || json="$(own_object container "$FNKC_USER" "$project" "$(recovery_container "$FNKC_USER" "$project")")"
  printf '%s' "$json"
}

# read_locked <image id>: checkout_read under the project lock, waiting at most CHECKOUT_LOCK_SECONDS.
read_locked() {
  lock_acquire "$(project_lock "$FNKC_USER" "$project")" "$CHECKOUT_LOCK_SECONDS"
  checkout_read "$FNKC_USER" "$project" "$1" "$FNKC_REQ_DIR"
}

# answer <state> [reason]: the CheckoutState, with the checkout found ($FNKC_REQ_DIR/found) when present.
answer() {
  local found='{}'
  [[ "$1" != present ]] || found="$(<"$FNKC_REQ_DIR/found")"
  jq -cn --argjson container "$container" --arg state "$1" --arg reason "${2-}" --argjson found "$found" '
    (if $container == null then {} else {container: $container} end)
    + {checkout: $state} + $found
    + (if $reason == "" then {} else {reason: $reason} end)'
  exit 0
}

project="$1"
attempt "$FNKC_REQ_DIR/container" project_container_json
[[ -z "$ATTEMPT_ERROR" ]] || fail "$ATTEMPT_ERROR"
container=null ref=''
if [[ -s "$FNKC_REQ_DIR/container" ]]; then
  container="$(jq -c --arg k "$LABEL_REPOSITORY" '.[0]
    | ((.Config.Labels // {} | objects | .[$k] | strings | {repository: .}) // {}) + {running: (.State.Running == true)}' \
    <"$FNKC_REQ_DIR/container")"
  ref="$(jq -r '.[0].Image // "" | strings' <"$FNKC_REQ_DIR/container")"
  is_match 'sha256:[0-9a-f]{64}' "$ref" 71 || fail 'cannot inspect container: unexpected image ID from docker'
  # Its image reads the checkout only when accepted under the active policy (provenance.sh).
  provenance_container_marked "$(<"$FNKC_REQ_DIR/container")"
  [[ "$PROVENANCE_OK" == true ]] || ref=''
fi
if [[ -z "$ref" ]]; then
  attempt "$FNKC_REQ_DIR/trusted" images_trusted_environment
  [[ -z "$ATTEMPT_ERROR" ]] || fail "$ATTEMPT_ERROR"
  ref="$(<"$FNKC_REQ_DIR/trusted")"
  ref="${ref%$'\n'}"
fi

if [[ -z "$ref" ]]; then
  # Without a volume there is no checkout, whichever images the host has.
  docker_capture -t 30 -- volume inspect -- "$(project_volume "$FNKC_USER" "$project" project)"
  if ((DOCKER_STATUS != 0 && DOCKER_STATUS != 124)) && _docker_only_missing; then answer none; fi
  answer unknown 'this host has no environment image to read the checkout with'
fi

attempt "$FNKC_REQ_DIR/found" read_locked "$ref"
[[ -z "$ATTEMPT_ERROR" ]] || answer unknown "$ATTEMPT_ERROR"
[[ -s "$FNKC_REQ_DIR/found" ]] || answer none
answer present
