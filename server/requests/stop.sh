#!/usr/bin/env bash
# stop <project> [<repository>]: stop the user's project container, keeping its volumes (docs/spec.md «Requests»;
# src/agent.ts stop, stopLocked, src/repository.ts sameRepository). StopResult:
#
#   {"stopped": false, "outcome": "absent"}            no container under the project's name
#   {"stopped": true,  "outcome": "already-stopped"}   it exists and does not run
#   {"stopped": true,  "outcome": "stopped"}           it ran; docker stop --time 90 ended it
#   {"stopped": false, "outcome": "other-repository", "otherRepository": "<label>"}
#       qualified stop (with <repository>, qualified-stop-v1): the container was created for another repository, or
#       has no repository label (then ""); it is left as it is
#
# Under the project lock, so a stop waits for a start in progress. A container under the name that is not the
# user's (labels and name, own_object) is refused before any docker stop.
# fnkc-capabilities: qualified-stop-v1
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
# agent.json lockDir; read by lock.sh when it is sourced below (until R45 sets it for every request).
# shellcheck disable=SC2034
FNKC_LOCK_DIR="$CFG_LOCK_DIR"
source "$FNKC_LIB/docker.sh"
source "$FNKC_LIB/lock.sh"

# How long a stop waits for the container before Docker kills it (STOP_SECONDS).
STOP_SECONDS=90

# repository_key <url>: what sameRepository compares: lowercase host and path without surrounding "/" and ".git",
# whichever form (ssh://, user@host:, https://), port or user. Anything else is compared as it is.
repository_key() {
  local LC_ALL=C url="${1-}" host path
  local re_url='^[A-Za-z]+://([^/@]+@)?([^/:]+)(:[0-9]+)?/(.*)$' re_scp='^[^/@:]+@([^/:]+):(.*)$'
  url="${url#"${url%%[![:space:]]*}"}"
  url="${url%"${url##*[![:space:]]}"}"
  if [[ "$url" == *[[:cntrl:]]* ]]; then
    printf '%s' "$url"
    return
  fi
  if [[ "$url" =~ $re_url ]]; then
    host="${BASH_REMATCH[2]}" path="${BASH_REMATCH[4]}"
  elif [[ "$url" =~ $re_scp ]]; then
    host="${BASH_REMATCH[1]}" path="${BASH_REMATCH[2]}"
  else
    printf '%s' "$url"
    return
  fi
  while [[ "$path" == /* ]]; do path="${path#/}"; done
  while [[ "$path" == */ ]]; do path="${path%/}"; done
  printf '%s/%s' "${host,,}" "${path%.git}"
}

same_repository() {
  local a b
  a="$(repository_key "$1")"
  b="$(repository_key "$2")"
  [[ "$a" == "$b" ]]
}

project="$1"
repository="${2-}"
name="$(project_container "$FNKC_USER" "$project")"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"

container="$(own_object container "$FNKC_USER" "$project" "$name")"
if [[ -z "$container" ]]; then
  jq -cn '{stopped: false, outcome: "absent"}'
  exit 0
fi

if [[ -n "$repository" ]]; then
  label="$(jq -r --arg k "$LABEL_REPOSITORY" '.[0].Config.Labels // {} | .[$k] // "" | strings' <<<"$container")"
  if [[ -z "$label" ]] || ! same_repository "$label" "$repository"; then
    # The label itself from the inspect JSON (a command substitution would drop trailing newlines).
    jq -c --arg k "$LABEL_REPOSITORY" \
      '{stopped: false, outcome: "other-repository", otherRepository: (.[0].Config.Labels // {} | .[$k] | if type == "string" then . else "" end)}' \
      <<<"$container"
    exit 0
  fi
fi

running="$(jq -r '.[0].State.Running == true' <<<"$container")"
if [[ "$running" != true ]]; then
  jq -cn '{stopped: true, outcome: "already-stopped"}'
  exit 0
fi

# Stopping keeps the volumes and never rewrites dependencies.
docker_ok -t "$((STOP_SECONDS + 30))" -- stop --time "$STOP_SECONDS" -- "$name" >/dev/null
jq -cn '{stopped: true, outcome: "stopped"}'
