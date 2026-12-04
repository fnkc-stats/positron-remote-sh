#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all [--account <name>] [--agent-config <file>] <user> | --all-users [--yes]
#
# Stops the running projects of one user, or of every user (before a reboot or an upgrade). Lists them first
# ("  <user>: <project> (since <start>)") and asks; --yes answers for scripts, and without a terminal it refuses
# rather than wait. Each project stops under its project lock, as a stop of the user's own would (server/lib/stop.sh
# stop_all), so a start in progress finishes first. Volumes are kept. A project that could not be stopped is named and
# the command exits 1; the others are still stopped. Journalled as admin-stop-all (user "*" with --all-users) once
# it was confirmed. A confirmed host-wide stop also sweeps leftover helpers of unlocked projects; with no running
# projects, this sweep happens without a prompt or an admin-stop-all journal line.
# Ported from positron-remote src/cli.ts (admin stop-all) and src/agent.ts stopAll.

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all [--account <name>] [--agent-config <file>] <user> | --all-users [--yes]'
users_setup "$usage" 'all-users yes' "$@"
all=0 yes=0
[[ "$USERS_FLAGS" != *" all-users "* ]] || all=1
[[ "$USERS_FLAGS" != *" yes "* ]] || yes=1
users=()
if ((all)); then
  ((${#USERS_ARGS[@]} == 0)) || die "$usage"
else
  ((${#USERS_ARGS[@]} == 1)) || die "$usage"
  check_user "${USERS_ARGS[0]}"
  users=("${USERS_ARGS[0]}")
fi
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"
# shellcheck source=server/lib/stop.sh
source "$FNKC_LIB/stop.sh"

joined() {
  local IFS=,
  printf '%s' "$*"
}

if ((all)); then
  listing="$(stop_users)"
  [[ -z "$listing" ]] || mapfile -t users <<<"$listing"
fi
shown=() count=0
for u in "${users[@]}"; do
  listing="$(stop_running "$u")"
  [[ -n "$listing" ]] || continue
  while read -r project started; do
    since=''
    [[ "$started" == - ]] || since=" (since ${started:0:10} ${started:11:5})"
    shown+=("  $u: $project$since")
    count=$((count + 1))
  done <<<"$listing"
done
if ((count == 0)); then
  printf 'no project is running\n'
  if ((all)); then sweep_helpers; fi
  exit 0
fi
printf '%s\n' "${shown[@]}"

question="Stop these $count project(s)? Unsaved work in their sessions is lost"
if ((! yes)); then
  [[ -t 0 ]] || die 'this needs a confirmation: run it in a terminal, or add --yes'
  answer=''
  read -r -p "$question [y/N] " answer || :
  answer="${answer#"${answer%%[![:space:]]*}"}"
  answer="${answer%"${answer##*[![:space:]]}"}"
  if ! [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    printf 'nothing stopped\n'
    exit 1
  fi
fi

who="${users[0]-}"
((! all)) || who='*'
users_journal stop-all "$who"
stopped=() failures=()
for u in "${users[@]}"; do
  stop_all "$u" "$_USERS_TMP"
  list="$(joined "${STOP_STOPPED[@]}")"
  [[ -z "$list" ]] || printf '%s: stopped %s\n' "$u" "${list//,/, }"
  for p in "${STOP_STOPPED[@]}"; do stopped+=("$u/$p"); done
  for f in "${STOP_FAILED[@]}"; do failures+=("$u: $f"); done
done
if ((all)); then sweep_helpers; fi
for f in "${failures[@]}"; do printf '%s: warning: could not stop %s\n' "$FNKC_LOG_TAG" "$f" >&2; done
journal_set stopped "$(joined "${stopped[@]}")" failed "$(joined "${failures[@]}")"
if ((${#failures[@]})); then
  users_fail "${#failures[@]} project(s) could not be stopped"
fi
journal_end ok
