#!/usr/bin/env bash
# capacity.sh: admission of a project start against the user's and the host's limits (docs/spec.md «Error codes»
# quota and capacity, «Lifecycle» admission; ported from positron-remote src/capacity.ts).
#
#   source "$FNKC_LIB/capacity.sh"     after config_load (config.sh) and lock.sh
#
#   memory_bytes <size>         bytes of a memory size (^[0-9]+[bkmgBKMG]?$, as agent.json), or die
#   capacity_admit <user> <host memory bytes>
#                               return 0 when one more container of limits.memory fits; else refuse with code
#                               quota (the user's own limits) or capacity (the host's). Only under the host lock.
#
# Every running container on the host counts with its memory limit, one without a limit as the whole host memory
# (helpers and other tools' containers included); the user's own are the running ones labelled fnkcsh.user=<user>.
# A refusal calls fail_code (request.sh) when the caller has it, else dies with the message: a library never
# answers the client itself.

# shellcheck shell=bash
[[ -n "${FNKC_CAPACITY_LOADED:-}" ]] && return 0
FNKC_CAPACITY_LOADED=1

# shellcheck source=server/lib/docker.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/docker.sh"

readonly FNKC_GIB=1073741824

memory_bytes() {
  local value="${1-}" n unit=1
  is_match '[0-9]{1,15}[bkmgBKMG]?' "$value" 16 || die "invalid memory size: '${value:0:32}'"
  n="${value%[bkmgBKMG]}"
  case "${value: -1}" in
    k | K) unit=1024 ;;
    m | M) unit=$((1024 ** 2)) ;;
    g | G) unit=$FNKC_GIB ;;
  esac
  n=$((10#$n))
  # Below 2^62 so that sums of a few of them never overflow bash arithmetic.
  ((n <= (1 << 62) / unit)) || die "memory size too large: '$value'"
  printf '%s\n' $((n * unit))
}

# _capacity_refuse <code> <message>
_capacity_refuse() {
  if declare -F fail_code >/dev/null; then fail_code "$1" "$2"; fi
  die "$2"
}

# _capacity_gib <bytes>: like toFixed(1) of GiB, e.g. 3.5g.
_capacity_gib() {
  local n="$1" sign='' t
  if ((n < 0)); then
    sign='-'
    n=$((-n))
  fi
  t=$(((n * 10 + FNKC_GIB / 2) / FNKC_GIB))
  printf '%s%d.%dg' "$sign" $((t / 10)) $((t % 10))
}

# _capacity_containers: inspect JSON array of every container on the host (gone ones skipped, as inspectAll).
_capacity_containers() {
  local ids i
  local -a idlist=()
  ids="$(docker_ok -- ps -aq --no-trunc)"
  if [[ -n "$ids" ]]; then mapfile -t idlist <<<"$ids"; fi
  if ((${#idlist[@]} == 0)); then
    printf '[]\n'
    return 0
  fi
  for i in "${idlist[@]}"; do
    is_match '[0-9a-f]{12,64}' "$i" 64 || die "docker: unexpected container id in listing"
  done
  docker_capture -- container inspect -- "${idlist[@]}"
  if ((DOCKER_STATUS != 0)) && ! _docker_only_missing; then die "cannot inspect containers: $(_docker_why)"; fi
  printf '%s\n' "${DOCKER_OUT:-[]}"
}

# Input: the inspect array. Output, one per line: the user's running containers, their memory, all running
# containers' memory, the user's projects (sorted, ", "), running containers without a memory limit (", "), "end"
# (so empty lists keep their lines). Projects that do not look like one are left out and such names shown as "?",
# so Docker output never reaches a message unchecked.
# shellcheck disable=SC2016 # a jq program, not shell
readonly _CAPACITY_JQ='
  def limited: (.HostConfig.Memory // 0) as $m | ($m | type) == "number" and $m > 0;
  def mem: if limited then .HostConfig.Memory else $host end;
  if type != "array" then error("not an array") else . end
  | map(objects | select(.State.Running == true)) as $running
  | ($running | map(select((.Config.Labels // {})[$u] == $user))) as $own
  | ($own | length),
    ($own | map(mem) | add // 0 | floor),
    ($running | map(mem) | add // 0 | floor),
    ($own | map((.Config.Labels // {})[$p] | strings | select(test("\\A[A-Za-z0-9][A-Za-z0-9_.-]{0,62}\\z")))
      | sort | join(", ")),
    ($running | map(select(limited | not) | (.Name // "" | tostring | ltrimstr("/"))
      | if test("\\A[A-Za-z0-9][A-Za-z0-9_.-]{0,254}\\z") then . else "?" end) | join(", ")),
    "end"
  | tostring'

capacity_admit() {
  local user="${1-}" host="${2-}" all summary requested max_mem reserve available cause
  local -a s=()
  check_user "$user"
  is_uint "$host" && ((host > 0)) || die "capacity: invalid host memory"
  declare -F is_lock_held >/dev/null && is_lock_held host || die "capacity_admit: the host lock is not held"
  : "${CFG_JSON:?capacity_admit: config_load first}"
  requested="$(memory_bytes "$CFG_LIMIT_MEMORY")"
  max_mem="$(memory_bytes "$CFG_MAX_MEMORY_PER_USER")"
  reserve="$(memory_bytes "$CFG_RESERVE_MEMORY")"
  all="$(_capacity_containers)"
  summary="$(jq -r --arg u "$LABEL_USER" --arg p "$LABEL_PROJECT" --arg user "$user" --argjson host "$host" \
    "$_CAPACITY_JQ" <<<"$all" 2>/dev/null)" || die "cannot inspect containers: unexpected output from docker"
  mapfile -t s <<<"$summary"
  ((${#s[@]} == 6)) && [[ "${s[5]}" == end ]] && is_uint "${s[0]}" && is_uint "${s[1]}" && is_uint "${s[2]}" ||
    die "cannot inspect containers: unexpected output from docker"

  if ((CFG_MAX_PROJECTS_PER_USER == 0)); then
    _capacity_refuse capacity \
      'this host admits no project starts at the moment (maxProjectsPerUser is 0); ask the administrator'
  fi
  if ((s[0] >= CFG_MAX_PROJECTS_PER_USER)); then
    _capacity_refuse quota \
      "concurrent project quota reached ($CFG_MAX_PROJECTS_PER_USER): stop another project (running: ${s[3]})"
  fi
  if ((s[1] + requested > max_mem)); then _capacity_refuse quota 'per-user memory budget exceeded'; fi
  available=$((host - reserve))
  if ((s[2] + requested > available)); then
    if [[ -n "${s[4]}" ]]; then
      cause="running containers without a memory limit count as the whole host: ${s[4]}; stop them or give them --memory"
    elif ((requested > available)); then
      cause="the host has $(_capacity_gib "$host") with $CFG_RESERVE_MEMORY reserved, less than the $CFG_LIMIT_MEMORY a project needs; lower limits.memory or reserveMemory"
    else
      cause="running containers already use $(_capacity_gib "${s[2]}") of $(_capacity_gib "$available"); stop another workload"
    fi
    _capacity_refuse capacity "host capacity reserved or exhausted: $cause"
  fi
  return 0
}
