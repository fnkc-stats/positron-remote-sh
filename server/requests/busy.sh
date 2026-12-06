#!/usr/bin/env bash
# busy <project>: what still computes in the user's running project, so Stop can show it before it ends them
# (docs/spec.md «Requests»; src/agent.ts busy, parseBusy). BusyProcess[]: [{"pid": n, "cpu": n, "what": "..."}],
# [] when the project has no running container. Read-only, no lock (as positron-remote).
#
# The container's `fnkc-projects busy` prints "<pid> <cpu> <what>" per line; the container is the user's own, so its
# output is untrusted text: lines that do not have that form are dropped, and jq writes every value.
# fnkc-capabilities: long-running-v1
# shellcheck source=server/lib/request.sh
source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"

# The account inside environment containers (CONTAINER_USER).
CONTAINER_USER=analyst

# parse_busy: parseBusy on stdin. Lines are trimmed; "what" may not hold a line terminator (as JavaScript's ".").
parse_busy() {
  jq -R -s -c '
    split("\n")
    | map(gsub("^\\s+|\\s+$"; "")
      | capture("^(?<pid>[0-9]+) (?<cpu>[0-9]+) (?<what>[^\\r\\n\\x{2028}\\x{2029}]+)$")
      | {pid: (.pid | tonumber), cpu: (.cpu | tonumber), what: (.what | gsub("^\\s+|\\s+$"; ""))})'
}

project="$1"
name="$(project_container "$FNKC_USER" "$project")"
container="$(own_object container "$FNKC_USER" "$project" "$name")"
if [[ -z "$container" || "$(jq -r '.[0].State.Running == true' <<<"$container")" != true ]]; then
  printf '[]\n'
  exit 0
fi

docker_capture -t 30 -- exec --user "$CONTAINER_USER" -- "$name" fnkc-projects busy
if ((DOCKER_STATUS != 0)); then
  why=''
  if ((DOCKER_STATUS == 124)); then
    why='operation timed out'
  else
    # The last line of its stderr, as positron-remote shows it.
    err="${DOCKER_ERR#"${DOCKER_ERR%%[![:space:]]*}"}"
    err="${err%"${err##*[![:space:]]}"}"
    why="${err##*$'\n'}"
  fi
  fail "could not tell what runs in $project: ${why:-exit code $DOCKER_STATUS}"
fi
parse_busy <<<"$DOCKER_OUT"
