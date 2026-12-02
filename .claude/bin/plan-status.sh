#!/usr/bin/env bash
# plan-status.sh [--expect <regex>] <plan.md> <ID> <status>: set the Status (last) cell of the row whose first
# cell is <ID>, under the plan's lock. For coordinators: one short call instead of a hand-written lock + sed.
#   --expect <regex>  write only if the current Status matches (anchored ERE), e.g. '^open$' to claim atomically
# Lock: docs/queue/.queue.lock for the rewrite queue, <dir>/.plan.lock for audit plans; stale after 10 minutes.
# Prints "<ID>: <old> -> <new>". Exit 3: row missing or --expect did not match (prints the current Status).
set -euo pipefail
if shopt -q inherit_errexit 2>/dev/null; then shopt -s inherit_errexit; fi

expect=""
if [ "${1:-}" = --expect ]; then
  expect="${2:-}"
  shift 2
fi
[ "$#" -eq 3 ] || {
  echo "usage: plan-status.sh [--expect <regex>] <plan.md> <ID> <status>" >&2
  exit 64
}
plan="$1" id="$2" status="$3"
[ -f "$plan" ] || {
  echo "no such plan: $plan" >&2
  exit 64
}
[[ "$id" =~ ^[A-Za-z]?[0-9]+[a-z]?$ ]] || {
  echo "bad ID: $id" >&2
  exit 64
}
# The status becomes one table cell: no pipes, backslashes or newlines
[[ "$status" =~ ^[^|\\]+$ ]] && [[ "$status" != *$'\n'* ]] || {
  echo "status must be one line without | or \\" >&2
  exit 64
}

dir="$(dirname -- "$plan")"
if [ "$(basename -- "$dir")" = queue ]; then lock="$dir/.queue.lock"; else lock="$dir/.plan.lock"; fi

tries=0
until mkdir -- "$lock" 2>/dev/null; do
  if [ -n "$(find "$lock" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
    rmdir -- "$lock" 2>/dev/null || true
    continue
  fi
  tries=$((tries + 1))
  [ "$tries" -lt 30 ] || {
    echo "lock busy: $lock" >&2
    exit 75
  }
  sleep 1
done
trap 'rmdir -- "$lock" 2>/dev/null || true' EXIT

old="$(awk -F'|' -v id="$id" '{ c = $2; gsub(/^ +| +$/, "", c) } c == id { s = $(NF - 1); gsub(/^ +| +$/, "", s); print s; exit }' "$plan")"
[ -n "$old" ] || {
  echo "no row $id in $plan" >&2
  exit 3
}
if [ -n "$expect" ] && ! [[ "$old" =~ $expect ]]; then
  echo "$id: $old (not changed: does not match $expect)"
  exit 3
fi

tmp="$(mktemp "$plan.XXXXXX")"
ID="$id" STATUS="$status" awk -F'|' -v OFS='|' '
  { c = $2; gsub(/^ +| +$/, "", c) }
  c == ENVIRON["ID"] && !done { $(NF - 1) = " " ENVIRON["STATUS"] " "; done = 1 }
  { print }' "$plan" >"$tmp"
cat -- "$tmp" >"$plan" && rm -f -- "$tmp"
echo "$id: $old -> $status"
