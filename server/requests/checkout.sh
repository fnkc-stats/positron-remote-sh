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
# checkout and one with a volume is unknown. The container, the image chosen from it and the volume are all read under
# the project lock, waiting at most 5 s for it (a start or removal must not run between the container read, the volume
# check and the mount; a long start is not waited for). A busy lock is unknown, with the container read after the
# wait. A container under the project's names that is not the user's is refused (an error).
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

# attempt <out file> <command...>: run the command in a background job, its stdout to the file and its stderr to
# <out file>.err. ATTEMPT_STATUS is its exit status; on failure ATTEMPT_ERROR is its last stderr line without the log
# tag, else empty: a refusal in there dies (FNKC_REFUSE_DIES) instead of answering for the whole request. Returns 0:
# call it as a plain command, never as a condition (errexit would be off inside the job too).
attempt() {
  local out="$1" rc=0
  shift
  ATTEMPT_ERROR='' ATTEMPT_STATUS=0
  (
    # shellcheck disable=SC2034 # read by refuse (request.sh)
    FNKC_REFUSE_DIES=1
    "$@"
  ) 2>"$out.err" >"$out" &
  wait "$!" || rc=$?
  ATTEMPT_STATUS="$rc"
  ((rc != 0)) || return 0
  ATTEMPT_ERROR="$(tail -n 1 -- "$out.err")"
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

# state_locked: under the project lock (waiting at most CHECKOUT_LOCK_SECONDS), the container to
# $FNKC_REQ_DIR/container and the checkout's state on stdout ({checkout, reason?} plus the checkout found). The
# container, the image chosen from it and the volume are read under the one lock, so a start or removal cannot change
# them in between. A failure before the read (a container that is not the user's, docker failing) ends the job; the
# read's own failure is unknown with its reason.
state_locked() {
  local ref=''
  lock_acquire "$(project_lock "$FNKC_USER" "$project")" "$CHECKOUT_LOCK_SECONDS"
  project_container_json >"$FNKC_REQ_DIR/container"
  if [[ -s "$FNKC_REQ_DIR/container" ]]; then
    ref="$(jq -r '.[0].Image // "" | strings' <"$FNKC_REQ_DIR/container")"
    is_match 'sha256:[0-9a-f]{64}' "$ref" 71 || die 'cannot inspect container: unexpected image ID from docker'
    # Its image reads the checkout only when accepted under the active policy (provenance.sh).
    provenance_container_marked "$(<"$FNKC_REQ_DIR/container")"
    [[ "$PROVENANCE_OK" == true ]] || ref=''
  fi
  [[ -n "$ref" ]] || ref="$(images_trusted_environment)"
  if [[ -z "$ref" ]]; then
    # Without a volume there is no checkout, whichever images the host has.
    docker_capture -t 30 -- volume inspect -- "$(project_volume "$FNKC_USER" "$project" project)"
    if ((DOCKER_STATUS != 0 && DOCKER_STATUS != 124)) && _docker_only_missing; then
      jq -cn '{checkout: "none"}'
    else
      jq -cn '{checkout: "unknown", reason: "this host has no environment image to read the checkout with"}'
    fi
    return 0
  fi
  attempt "$FNKC_REQ_DIR/found" checkout_read "$FNKC_USER" "$project" "$ref" "$FNKC_REQ_DIR"
  if [[ -n "$ATTEMPT_ERROR" ]]; then
    jq -cn --arg reason "$ATTEMPT_ERROR" '{checkout: "unknown", reason: $reason}'
  elif [[ -s "$FNKC_REQ_DIR/found" ]]; then
    jq -c '{checkout: "present"} + .' <"$FNKC_REQ_DIR/found"
  else
    jq -cn '{checkout: "none"}'
  fi
}

# answer <state json>: the CheckoutState, with the container in $FNKC_REQ_DIR/container when there is one.
answer() {
  local container=null
  if [[ -s "$FNKC_REQ_DIR/container" ]]; then
    container="$(jq -c --arg k "$LABEL_REPOSITORY" '.[0]
      | ((.Config.Labels // {} | objects | .[$k] | strings | {repository: .}) // {}) + {running: (.State.Running == true)}' \
      <"$FNKC_REQ_DIR/container")"
  fi
  jq -cn --argjson container "$container" --argjson state "$1" '
    (if $container == null then {} else {container: $container} end) + $state'
  exit 0
}

project="$1"
attempt "$FNKC_REQ_DIR/state" state_locked
if ((ATTEMPT_STATUS == FNKC_BUSY_STATUS)); then
  # A start or removal holds the project: the checkout is unknown, the container is read as it is after the wait.
  busy="$ATTEMPT_ERROR"
  attempt "$FNKC_REQ_DIR/container" project_container_json
  [[ -z "$ATTEMPT_ERROR" ]] || fail "$ATTEMPT_ERROR"
  answer "$(jq -cn --arg reason "$busy" '{checkout: "unknown", reason: $reason}')"
fi
[[ -z "$ATTEMPT_ERROR" ]] || fail "$ATTEMPT_ERROR"
answer "$(<"$FNKC_REQ_DIR/state")"
