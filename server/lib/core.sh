#!/usr/bin/env bash
# core.sh: the base every server script sources first (docs/conventions.md).
#
#   source "$FNKC_LIB/core.sh"
#
# It turns on strict mode and provides:
#   log <priority> <message...>   one line to journald via logger, or to stderr (see FNKC_LOG)
#   die <message...>              log at err, print "fnkc-ctl-sh: <message>" to stderr, exit 1
#   die_status <status> <msg...>  the same with an explicit exit status (1-125)
#   refuse [--code <code>] <message...>   a refusal written for the user: here it dies like die (code busy: with
#                                 status FNKC_BUSY_STATUS, 75); in a gateway request, request.sh makes it the
#                                 request's error reply (message and code)
#   is_match <regex> <value> [max]       anchored ERE match in the C locale, with a length cap
#   require_match <what> <regex> <value> [max]   is_match or die "invalid <what>"
#   is_uint <value>               decimal integer without sign or leading zeros
#   on_exit <function>            run <function> at exit (the one EXIT trap: never `trap … EXIT` elsewhere)
#
# Validation rules (Bash rules in CLAUDE.md): every untrusted value (gateway argument, file name, Docker output) goes
# through is_match/require_match before use. The pattern is anchored here (^(...)$), so callers write it without ^ and
# $. Independently of the pattern, a value is refused when it is empty, starts with "-" (it could be read as an
# option), contains a control character (newline, tab, ESC...) or is longer than <max> bytes (default 256). Matching
# runs with LC_ALL=C, so ranges like [a-z] are ASCII only and Unicode look-alikes never match.
#
# "--" discipline: validated values are still passed after "--" (or as the value of an explicit option) to every
# command that takes options: docker, git, rm, logger, jq --arg. Never eval, never bash -c with input.

# shellcheck shell=bash
[[ -n "${FNKC_CORE_LOADED:-}" ]] && return 0
FNKC_CORE_LOADED=1

set -euo pipefail
shopt -s inherit_errexit

# Name in log lines and messages; scripts may set it before sourcing core.sh.
: "${FNKC_LOG_TAG:=fnkc-ctl-sh}"
# auto: journald via logger when /dev/log is a socket, else stderr; journal: always logger; stderr: never logger.
: "${FNKC_LOG:=auto}"

# Default length cap for validated values, in bytes.
FNKC_MAX_ARG=256
# Exit status of a refusal with code busy (a lock not free in time, lock.sh); serve answers it with code busy.
readonly FNKC_BUSY_STATUS=75

# _fnkc_oneline <text>: control characters (newlines included) replaced by "?", so one call is one log line and input
# cannot forge extra lines.
_fnkc_oneline() {
  local LC_ALL=C
  printf '%s' "${1//[[:cntrl:]]/?}"
}

# _fnkc_journal <priority> <message>: send to journald through logger; fails when FNKC_LOG/the host say stderr or
# logger is missing or fails.
_fnkc_journal() {
  case "$FNKC_LOG" in
    journal) ;;
    stderr) return 1 ;;
    *) [[ -S /dev/log ]] || return 1 ;;
  esac
  command -v logger >/dev/null 2>&1 || return 1
  logger -t "$FNKC_LOG_TAG" -p "user.$1" -- "$2" 2>/dev/null
}

log() {
  local prio="${1:-}"
  shift || true
  case "$prio" in
    debug | info | notice | warning | err | crit) ;;
    *) prio=err ;;
  esac
  local msg
  msg="$(_fnkc_oneline "$*")"
  _fnkc_journal "$prio" "$msg" || printf '%s[%s]: %s\n' "$FNKC_LOG_TAG" "$prio" "$msg" >&2
}

die_status() {
  local status="${1:-}"
  shift || true
  if ! [[ "$status" =~ ^[1-9][0-9]{0,2}$ ]] || ((status > 125)); then status=1; fi
  local msg
  msg="$(_fnkc_oneline "$*")"
  _fnkc_journal err "$msg" || true
  printf '%s: %s\n' "$FNKC_LOG_TAG" "$msg" >&2
  exit "$status"
}

die() {
  die_status 1 "$@"
}

# refuse: the one seam for refusals written for the user (a project object that is not theirs, an image the host does
# not allow, a docker call that failed, said in our own words). Library code calls refuse, never fail or a
# `declare -F fail` probe; die stays for broken invariants, which a request answers as "internal error". Outside a
# request (admin commands, tests) a refusal is a die; request.sh replaces this function. Never pass docker's stderr:
# _docker_why gives the message for a docker failure (docs/conventions.md, R42).
refuse() {
  local code=''
  if [[ "${1-}" == --code ]]; then
    code="${2-}"
    shift 2 || shift
  fi
  [[ "$code" != busy ]] || die_status "$FNKC_BUSY_STATUS" "$@"
  die "$@"
}

is_match() {
  local regex="${1:-}" value="${2-}" max="${3:-$FNKC_MAX_ARG}"
  local LC_ALL=C
  [[ -n "$regex" && "$max" =~ ^[1-9][0-9]*$ ]] || return 2
  [[ -n "$value" ]] || return 1
  ((${#value} <= max)) || return 1
  [[ "$value" != -* ]] || return 1
  [[ "$value" != *[[:cntrl:]]* ]] || return 1
  [[ "$value" =~ ^($regex)$ ]]
}

require_match() {
  local what="${1:-value}" regex="${2:-}" value="${3-}" max="${4:-$FNKC_MAX_ARG}"
  local rc=0
  is_match "$regex" "$value" "$max" || rc=$?
  case "$rc" in
    0) return 0 ;;
    2) die "require_match: bad pattern or limit for $what" ;;
    *) die "invalid $what" ;;
  esac
}

is_uint() {
  is_match '0|[1-9][0-9]*' "${1-}" 19
}

# on_exit <function>: run <function> when this process exits, however it exits (exit, die, a signal turned into exit
# by a HUP/TERM trap). core.sh owns the one EXIT trap: libraries and scripts register handlers here and never set it
# (a second `trap … EXIT` would replace the first one silently). Handlers run once each, the last registered first,
# each in its own subshell under strict mode, so a failing or dying handler does not skip the others; the process
# keeps its exit status, which handlers read in ON_EXIT_STATUS. A subshell starts with no handlers: bash resets the
# trap there, and its own on_exit calls never run the parent's handlers at the subshell's exit.
_FNKC_ON_EXIT=() _FNKC_ON_EXIT_PID='' ON_EXIT_STATUS=0
on_exit() {
  local fn="${1-}" h
  declare -F -- "$fn" >/dev/null || die "on_exit: no function '$(_fnkc_oneline "$fn")'"
  if [[ "$_FNKC_ON_EXIT_PID" != "$BASHPID" ]]; then
    _FNKC_ON_EXIT=() _FNKC_ON_EXIT_PID="$BASHPID"
  fi
  for h in "${_FNKC_ON_EXIT[@]}"; do [[ "$h" != "$fn" ]] || return 0; done
  _FNKC_ON_EXIT+=("$fn")
  trap _fnkc_on_exit EXIT
}

_fnkc_on_exit() {
  ON_EXIT_STATUS=$?
  local i
  for ((i = ${#_FNKC_ON_EXIT[@]} - 1; i >= 0; i--)); do
    set +e
    (
      set -e
      "${_FNKC_ON_EXIT[i]}"
    )
    set -e
  done
  exit "$ON_EXIT_STATUS"
}
