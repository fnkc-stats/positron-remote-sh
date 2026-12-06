#!/usr/bin/env bash
# docker.sh: the docker CLI with timeouts, ownership-checked lookups and helper containers (ported from
# positron-remote src/docker.ts, src/helper.ts and Agent.own in src/agent.ts).
#
#   source "$FNKC_LIB/docker.sh"
#
#   docker_capture [-t secs] -- <args...>   run docker; sets DOCKER_OUT, DOCKER_ERR, DOCKER_STATUS (124: timed out)
#                                           and returns 0, so a caller's `||` never turns off errexit in here
#   docker_ok [-t secs] -- <args...>        run docker; print its stdout, or die with its error (also on timeout)
#   docker_inspect <kind> <name>            inspect array of one object, or nothing when it does not exist
#   own_object <kind> <user> <project> <name>
#                                           the object's inspect JSON if it is the user's project object, nothing
#                                           if it does not exist; anything else under the name dies with
#                                           "refusing <kind> not owned by this user/project: <name>"
#   find_owned <kind> <user> [project]      JSON array of the user's (project's) objects that pass is_owned
#   run_helper [-o file] [-e file] <kind> <user> <project> <secs> <exited> -- <args...>
#                                           a helper container; sets HELPER_STATUS (124: timed out), refuses on overflow
#   remove_helpers <user> <project>         remove this project's leftover helper containers
#   sweep_helpers                           remove leftover labelled helpers of unlocked projects (requires lock.sh)
#
# Kinds are container, volume and network. Every docker call has a deadline (FNKC_DOCKER_TIMEOUT, default 120 s,
# as exec.ts): `timeout` sends TERM, then KILL 5 s later. A killed docker CLI may leave its container running, which
# is why helpers are removed by name.
#
# Use docker_ok inside "$(...)": a die there stops the caller through errexit. Do not call own_object or find_owned
# as an `if` or `||` condition: errexit is off there, so a refusal would read as "not found". Assign first, then test.

# shellcheck shell=bash
[[ -n "${FNKC_DOCKER_LOADED:-}" ]] && return 0
FNKC_DOCKER_LOADED=1

# shellcheck source=server/lib/names.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/names.sh"

: "${FNKC_DOCKER_TIMEOUT:=120}"
DOCKER_OUT="" DOCKER_ERR="" DOCKER_STATUS=0 HELPER_STATUS=0

# Options of every helper (helper.ts HELPER_OPTIONS): docker-init as PID 1 so it dies on a signal, no log driver,
# read-only image, no network, no capabilities, no privilege gain. The caller adds the user, memory and process
# limits, and any capability it needs back.
readonly -a HELPER_OPTIONS=(--init --log-driver none --read-only --stop-timeout 1 --network none
  --security-opt no-new-privileges --cap-drop ALL --cpus 1)
readonly HELPER_OUTPUT_MAX=$((8 * 1024 * 1024))

# _docker_secs <secs>: a positive whole number of seconds or die.
_docker_secs() {
  [[ "${1-}" =~ ^[1-9][0-9]{0,4}$ ]] || die "docker: invalid timeout"
}

docker_capture() {
  local secs="$FNKC_DOCKER_TIMEOUT" errf rc=0
  if [[ "${1-}" == -t ]]; then
    secs="${2-}"
    shift 2 || die "docker_capture: -t needs a value"
  fi
  [[ "${1-}" == -- ]] || die "docker_capture: missing --"
  shift
  _docker_secs "$secs"
  errf="$(mktemp)"
  DOCKER_OUT="$(timeout -k 5 -- "$secs" docker "$@" 2>"$errf")" || rc=$?
  DOCKER_ERR="$(<"$errf")"
  rm -f -- "$errf"
  # timeout: 124 when the deadline passed, 137 when docker had to be killed after it
  if ((rc == 137)); then rc=124; fi
  DOCKER_STATUS=$rc
  return 0
}

# _docker_why: why the last docker call failed, for a message (exec.ts runOk; die and log make it one line).
# Outside a gateway request (admin commands): DOCKER_ERR trimmed, or the exit code when it is empty. Inside one
# (request.sh loaded, FNKC_REQ_DIR set) docker's stderr never reaches the client, as it can name other users'
# objects (a mixed inspect failure in find_owned): it goes to the request's journal line only (`warnings`,
# "docker: …"), and the message is "docker failed with exit code <n> (details in the server journal)". A timeout is
# "operation timed out" either way.
_docker_why() {
  if ((DOCKER_STATUS == 124)); then
    printf 'operation timed out'
    return
  fi
  local why="$DOCKER_ERR"
  why="${why#"${why%%[![:space:]]*}"}"
  why="${why%"${why##*[![:space:]]}"}"
  if [[ -n "${FNKC_REQ_DIR-}" ]] && declare -F journal_warn >/dev/null; then
    journal_warn "docker: $(_fnkc_oneline "${why:-exit code $DOCKER_STATUS}")" || true
    printf 'docker failed with exit code %s (details in the server journal)' "$DOCKER_STATUS"
    return
  fi
  printf '%s' "${why:-exit code $DOCKER_STATUS}"
}

# docker_exec_why <status> <stderr>: why a `docker exec` in the user's own, ownership-checked container failed, for
# a reply (R99). The command's own stderr is the user's own text and stays visible, as positron-remote shows it.
# Docker's errors go through _docker_why (in a gateway request: to the journal only): the CLI's exit statuses
# 125-127 (exec could not run the command) and any stderr line in the form of a Docker CLI or daemon error. A
# timeout is "operation timed out". Empty when the command failed without a message.
docker_exec_why() {
  local DOCKER_STATUS="$1" DOCKER_ERR="$2"
  local docker_line=$'\n''(Error( response from daemon)?:|OCI runtime |Cannot connect to the Docker daemon|error during connect|permission denied while trying to connect to the Docker daemon)'
  if ((DOCKER_STATUS >= 124 && DOCKER_STATUS <= 127)) || [[ $'\n'"$DOCKER_ERR" =~ $docker_line ]]; then
    _docker_why
    return
  fi
  local why="$DOCKER_ERR"
  why="${why#"${why%%[![:space:]]*}"}"
  printf '%s' "${why%"${why##*[![:space:]]}"}"
}

docker_ok() {
  docker_capture "$@"
  if ((DOCKER_STATUS != 0)); then
    local -a args=("$@")
    while ((${#args[@]})) && [[ "${args[0]}" != -- ]]; do args=("${args[@]:1}"); done
    # The verb and its subcommand ("docker volume create"), never an option or an argument of the call.
    local what="docker${args[1]+ ${args[1]}}"
    if [[ "${args[2]-}" =~ ^[a-z]+$ ]]; then what+=" ${args[2]}"; fi
    refuse "$what: $(_docker_why)"
  fi
  [[ -z "$DOCKER_OUT" ]] || printf '%s\n' "$DOCKER_OUT"
}

# _docker_kind <kind>: container, volume or network.
_docker_kind() {
  case "${1-}" in
    container | volume | network) ;;
    *) die "docker: unknown object kind" ;;
  esac
}

# _docker_only_missing: DOCKER_ERR is not empty and every line says an object does not exist (docker.ts onlyMissing).
# Docker 28 words a missing network "Error response from daemon: network <name> not found" (no "no such"); only
# that whole line counts, so a not-found deeper in another error (endpoint setup) is still a failure.
_docker_only_missing() {
  local line seen=0
  local net_missing='^(error( response from daemon)?: )?network [^[:space:]]+ not found[[:space:]]*$'
  while IFS= read -r line; do
    [[ -n "${line//[[:space:]]/}" ]] || continue
    shopt -s nocasematch
    if ! [[ "$line" =~ no\ such\ (object|container|image|volume|network) || "$line" =~ $net_missing ]]; then
      shopt -u nocasematch
      return 1
    fi
    shopt -u nocasematch
    seen=1
  done <<<"$DOCKER_ERR"
  ((seen))
}

docker_inspect() {
  local kind="${1-}" name="${2-}"
  _docker_kind "$kind"
  is_match '[A-Za-z0-9][A-Za-z0-9_.-]*' "$name" 255 || die "docker: invalid $kind name"
  docker_capture -- "$kind" inspect -- "$name"
  if ((DOCKER_STATUS != 0)); then
    _docker_only_missing && return 0
    refuse "cannot inspect $kind: $(_docker_why)"
  fi
  jq -e 'type == "array" and length == 1' <<<"$DOCKER_OUT" >/dev/null 2>&1 ||
    die "cannot inspect $kind: unexpected output from docker"
  printf '%s\n' "$DOCKER_OUT"
}

own_object() {
  local kind="${1-}" user="${2-}" project="${3-}" name="${4-}" json
  _docker_kind "$kind"
  check_user "$user"
  check_project "$project"
  is_project_object_name "$kind" "$user" "$project" "$name" ||
    die "own_object: $name is not a name of this user's project"
  json="$(docker_inspect "$kind" "$name")"
  [[ -n "$json" ]] || return 0
  is_owned "$kind" "$user" "$project" "$json" || refuse "refusing $kind not owned by this user/project: $name"
  printf '%s\n' "$json"
}

find_owned() {
  local kind="${1-}" user="${2-}" project="${3-}" ids objs keep='' i obj owner_project
  local -a filters idlist=() objlist=()
  _docker_kind "$kind"
  check_user "$user"
  [[ -z "$project" ]] || check_project "$project"
  filters=(--filter "label=$LABEL_MANAGED=1" --filter "label=$LABEL_USER=$user")
  [[ -z "$project" ]] || filters+=(--filter "label=$LABEL_PROJECT=$project")
  if [[ "$kind" == container ]]; then
    ids="$(docker_ok -- ps -aq --no-trunc "${filters[@]}")"
  else
    ids="$(docker_ok -- "$kind" ls -q "${filters[@]}")"
  fi
  if [[ -n "$ids" ]]; then mapfile -t idlist <<<"$ids"; fi
  for i in "${idlist[@]}"; do
    is_match '[A-Za-z0-9][A-Za-z0-9_.-]*' "$i" 255 || die "docker: unexpected $kind id in listing"
  done
  if ((${#idlist[@]} == 0)); then
    printf '[]\n'
    return 0
  fi
  # Objects listed a moment ago may be gone (other users' --rm helpers): docker prints the rest and fails.
  docker_capture -- "$kind" inspect -- "${idlist[@]}"
  if ((DOCKER_STATUS != 0)) && ! _docker_only_missing; then refuse "cannot inspect ${kind}s: $(_docker_why)"; fi
  # Objects go to jq on stdin, never as an argument: Linux caps one argument at 128 KiB.
  objs="$(jq -c 'if type == "array" then .[] else error("not an array") end' <<<"${DOCKER_OUT:-[]}" 2>/dev/null)" ||
    die "cannot inspect ${kind}s: unexpected output from docker"
  if [[ -n "$objs" ]]; then mapfile -t objlist <<<"$objs"; fi
  for obj in "${objlist[@]}"; do
    if [[ -n "$project" ]]; then
      owner_project="$project"
    else
      owner_project="$(jq -r --arg kind "$kind" --arg p "$LABEL_PROJECT" \
        '(if $kind == "container" then .Config.Labels else .Labels end) // {} | .[$p] | strings' <<<"$obj")"
    fi
    if is_owned "$kind" "$user" "$owner_project" "$obj"; then keep+="$obj"$'\n'; fi
  done
  jq -cs '.' <<<"$keep"
}

# _helper_remove <name>: docker rm -f; a container that is already gone or being removed is fine.
_helper_remove() {
  docker_capture -t 30 -- rm -f -- "$1"
  ((DOCKER_STATUS != 0)) || return 0
  shopt -s nocasematch
  if [[ "$DOCKER_ERR" =~ no\ such\ container|already\ in\ progress ]]; then
    shopt -u nocasematch
    return 0
  fi
  shopt -u nocasematch
  log warning "could not remove the helper container $1: $(_docker_why)"
}

# Matched by the exact name (is_helper_of), never by a prefix or Docker's name filter (a substring match). A listing
# failure is only a warning, as in helper.ts: the caller's own helper still runs.
remove_helpers() {
  local user="${1-}" project="${2-}" name
  local -a names=()
  check_user "$user"
  check_project "$project"
  docker_capture -t 30 -- ps -a --format '{{.Names}}'
  if ((DOCKER_STATUS != 0)); then
    log warning "could not list leftover helper containers: $(_docker_why)"
    return 0
  fi
  if [[ -n "$DOCKER_OUT" ]]; then mapfile -t names <<<"$DOCKER_OUT"; fi
  for name in "${names[@]}"; do
    name="${name//[[:space:]]/}"
    if is_helper_of "$user" "$project" "$name"; then _helper_remove "$name"; fi
  done
}

# Recheck the listed helper's immutable ID, exact name and labels under its project lock.
_sweep_helper() {
  local id="$1" name="$2" kind="$3" user="$4" project="$5"
  docker_capture -t 30 -- container inspect -- "$id"
  if ((DOCKER_STATUS != 0)); then
    _docker_only_missing || log warning "could not inspect leftover helper $id: $(_docker_why)"
    return 0
  fi
  if jq -e --arg id "$id" --arg name "/$name" --arg k "$HELPER_LABEL_KIND" --arg kind "$kind" \
    --arg u "$HELPER_LABEL_USER" --arg user "$user" --arg p "$HELPER_LABEL_PROJECT" --arg project "$project" '
      length == 1 and (.[0] | .Id == $id and .Name == $name
        and (.Config.Labels | .[$k] == $kind and .[$u] == $user and .[$p] == $project))
    ' <<<"$DOCKER_OUT" >/dev/null 2>&1; then
    _helper_remove "$id"
  fi
}

sweep_helpers() {
  local id name extra rest kind user project rc
  docker_capture -t 30 -- ps -a --no-trunc --filter "label=$HELPER_LABEL_KIND" --format '{{.ID}} {{.Names}}'
  if ((DOCKER_STATUS != 0)); then
    log warning "could not list leftover helper containers: $(_docker_why)"
    return 0
  fi
  while IFS=' ' read -r id name extra; do
    [[ -z "$extra" ]] && is_match '[0-9a-f]{64}' "$id" 64 || continue
    rest="${name#"$FNKC_PREFIX."}"
    kind="${rest%%.*}" rest="${rest#*.}"
    user="${rest%%.*}" rest="${rest#*.}"
    project="${rest%.*}"
    is_helper_of "$user" "$project" "$name" || continue
    rc=0
    (
      lock_acquire "$(project_lock "$user" "$project")" 0 2>/dev/null
      _sweep_helper "$id" "$name" "$kind" "$user" "$project"
    ) &
    wait "$!" || rc=$?
    if ((rc != 0 && rc != FNKC_BUSY_STATUS)); then
      log warning "could not check leftover helper $id under its project lock (exit status $rc)"
    fi
  done <<<"$DOCKER_OUT"
}

# _helper_id: 12 random hex digits.
_helper_id() {
  local id
  id="$(od -An -tx1 -N6 /dev/urandom)"
  id="${id//[^0-9a-f]/}"
  [[ "$id" =~ ^[0-9a-f]{12}$ ]] || die "helper: no random id"
  printf '%s' "$id"
}

# run_helper: the caller holds the project's lock, so no other helper of this project runs and leftovers (from a
# gateway that died while its helper ran) are removed first. <exited> lists the exit codes, space-separated, that mean
# the container ran to its end and --rm removed it; after any other outcome it is removed by name. Output goes to
# -o/-e files when given, else to this process's stdout/stderr. Oversized output is never forwarded.
run_helper() {
  local out=/dev/stdout err=/dev/stderr kind user project secs exited name code clean=0
  local capture stdout_size stderr_size too_large=0 capture_failed=0
  local -a codes=()
  while [[ "${1-}" == -o || "${1-}" == -e ]]; do
    [[ -n "${2-}" ]] || die "run_helper: $1 needs a file"
    if [[ "$1" == -o ]]; then out="$2"; else err="$2"; fi
    shift 2
  done
  (($# >= 6)) || die "run_helper: missing arguments"
  kind="$1" user="$2" project="$3" secs="$4" exited="$5"
  [[ "$6" == -- ]] || die "run_helper: missing --"
  shift 6
  [[ "$exited" =~ ^[0-9]{1,3}( [0-9]{1,3})*$ ]] || die "run_helper: invalid exit codes"
  _docker_secs "$secs"
  name="$(helper_container "$kind" "$user" "$project" "$(_helper_id)")"
  remove_helpers "$user" "$project"
  capture="$(mktemp -d -- "${FNKC_REQ_DIR:-${TMPDIR:-/tmp}}/helper.XXXXXX")" ||
    refuse 'cannot create helper output files'
  HELPER_STATUS=0
  (
    # Bash uses KiB outside POSIX mode. Allow one extra block to distinguish overflow from an exact fit.
    set +o posix
    ulimit -f "$((HELPER_OUTPUT_MAX / 1024 + 1))" || exit 125
    exec timeout -k 5 -- "$secs" docker run --rm --name "$name" \
      --label "$HELPER_LABEL_KIND=$kind" --label "$HELPER_LABEL_USER=$user" --label "$HELPER_LABEL_PROJECT=$project" \
      "${HELPER_OPTIONS[@]}" "$@"
  ) >"$capture/out" 2>"$capture/err" || HELPER_STATUS=$?
  if ! stdout_size="$(stat -c '%s' -- "$capture/out")" || ! stderr_size="$(stat -c '%s' -- "$capture/err")"; then
    capture_failed=1
  elif ((stdout_size > HELPER_OUTPUT_MAX || stderr_size > HELPER_OUTPUT_MAX)); then
    too_large=1
  elif ! cat -- "$capture/out" >"$out" || ! cat -- "$capture/err" >"$err"; then
    capture_failed=1
  fi
  rm -rf -- "$capture" || capture_failed=1
  if ((too_large || capture_failed)); then
    _helper_remove "$name"
    ((! too_large)) || refuse "helper output exceeded $HELPER_OUTPUT_MAX bytes"
    refuse 'could not capture helper output'
  fi
  if ((HELPER_STATUS == 137)); then HELPER_STATUS=124; fi
  read -ra codes <<<"$exited"
  for code in "${codes[@]}"; do
    if ((code == HELPER_STATUS)) && ((HELPER_STATUS != 124)); then clean=1; fi
  done
  ((clean)) || _helper_remove "$name"
  return 0
}
