# shellcheck shell=bash
# stop.sh: stopping project containers, shared by the stop request and the admin commands remove-user and stop-all
# (docs/spec.md «Requests», «Admin commands»; ported from positron-remote src/agent.ts stopLocked and stopAll).
#
#   source "$FNKC_LIB/docker.sh"; source "$FNKC_LIB/lock.sh"   first (the lock directory set)
#   source "$FNKC_LIB/stop.sh"
#
#   stop_container <name>         docker stop --time 90, or die with docker's error (also on a timeout)
#   stop_project <user> <project> the caller holds the project lock: stop the project's container if it is the
#                                 user's and runs; prints absent, already-stopped or stopped (stopLocked)
#   stop_running <user>           the user's running project containers, "<project> <started at>" per line, sorted
#                                 (the start time as Docker gives it, or "-")
#   stop_users                    the users with a managed container on this host, by label, sorted
#   stop_all <user> <dir>         stop each of stop_running's projects under its project lock (stopAll); sets
#                                 STOP_STOPPED (the projects it stopped) and STOP_FAILED ("<project>: <why>")
#
# Each stop of stop_all runs in a background subshell that is waited for, never in "( ... ) || ..." (errexit would
# be off in there, and a refusal inside a "$(...)" would pass as a stop): one failure is recorded and the loop goes
# on. Its files go to <dir>, a private folder of the caller.

[[ -n "${FNKC_STOP_LOADED:-}" ]] && return 0
FNKC_STOP_LOADED=1

# How long a stop waits for the container before Docker kills it (agent.ts STOP_SECONDS).
readonly STOP_SECONDS=90
STOP_STOPPED=() STOP_FAILED=()

stop_container() {
  # Stopping keeps the volumes and never rewrites dependencies.
  docker_ok -t "$((STOP_SECONDS + 30))" -- stop --time "$STOP_SECONDS" -- "${1-}" >/dev/null
}

stop_project() {
  local user="${1-}" project="${2-}" name json running
  name="$(project_container "$user" "$project")"
  json="$(own_object container "$user" "$project" "$name")"
  if [[ -z "$json" ]]; then
    printf 'absent\n'
    return 0
  fi
  running="$(jq -r '.[0].State.Running == true' <<<"$json")"
  if [[ "$running" != true ]]; then
    printf 'already-stopped\n'
    return 0
  fi
  stop_container "$name"
  printf 'stopped\n'
}

stop_running() {
  local user="${1-}" containers lines line project name started expected
  local -a found=()
  containers="$(find_owned container "$user")"
  lines="$(jq -r --arg p "$LABEL_PROJECT" '.[] | select(.State.Running == true)
    | [(.Config.Labels[$p] // ""), (.Name // "" | ltrimstr("/")), (.State.StartedAt // "" | strings)] | @tsv' \
    <<<"$containers")"
  [[ -z "$lines" ]] || mapfile -t found <<<"$lines"
  for line in "${found[@]}"; do
    IFS=$'\t' read -r project name started <<<"$line"
    # Project containers only (isProjectContainer): not a recovery container, whatever its state.
    is_project "$project" || continue
    expected="$(project_container "$user" "$project")"
    [[ "$name" == "$expected" ]] || continue
    is_match '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9:]+)?' "$started" 64 && [[ "$started" != 0001-* ]] ||
      started=-
    printf '%s %s\n' "$project" "$started"
  done | LC_ALL=C sort
}

stop_users() {
  local ids all u
  local -a idlist=() users=()
  ids="$(docker_ok -- ps -q --no-trunc --filter "label=$LABEL_MANAGED=1")"
  [[ -z "$ids" ]] || mapfile -t idlist <<<"$ids"
  for u in "${idlist[@]}"; do
    is_match '[A-Za-z0-9][A-Za-z0-9_.-]*' "$u" 255 || die "docker: unexpected container id in listing"
  done
  ((${#idlist[@]})) || return 0
  # A container gone since the listing is simply not there; anything else fails.
  docker_capture -- container inspect -- "${idlist[@]}"
  if ((DOCKER_STATUS != 0)) && ! _docker_only_missing; then refuse "cannot inspect containers: $(_docker_why)"; fi
  all="${DOCKER_OUT:-[]}"
  all="$(jq -r --arg u "$LABEL_USER" 'if type == "array" then .[] | .Config.Labels[$u] // "" | strings
    else error("not an array") end' <<<"$all" 2>/dev/null)" ||
    die "cannot inspect containers: unexpected output from docker"
  [[ -z "$all" ]] || mapfile -t users <<<"$all"
  for u in "${users[@]}"; do
    ! is_user "$u" || printf '%s\n' "$u"
  done | LC_ALL=C sort -u
}

stop_all() {
  local user="${1-}" dir="${2-}" listing project rc why i=0
  local -a running=()
  check_user "$user"
  [[ -d "$dir" ]] || die "stop_all: no folder $dir"
  STOP_STOPPED=() STOP_FAILED=()
  listing="$(stop_running "$user")"
  [[ -z "$listing" ]] || mapfile -t running <<<"$listing"
  for project in "${running[@]}"; do
    project="${project%% *}"
    rc=0
    (with_lock "$(project_lock "$user" "$project")" "$FNKC_LOCK_TIMEOUT" -- stop_project "$user" "$project") \
      >"$dir/stop-$i.out" 2>"$dir/stop-$i.err" &
    wait "$!" || rc=$?
    if ((rc == 0)); then
      [[ "$(<"$dir/stop-$i.out")" != stopped ]] || STOP_STOPPED+=("$project")
    else
      why="$(tail -n 1 -- "$dir/stop-$i.err")"
      why="${why#"$FNKC_LOG_TAG: "}"
      STOP_FAILED+=("$project: ${why:-exit status $rc}")
    fi
    i=$((i + 1))
  done
}
