#!/usr/bin/env bash
# ci-wait.sh <pr> [max-seconds]: wait quietly for a PR's checks, then print a compact verdict.
# For agents: one foreground Bash call (timeout 600000) instead of background tasks and polling turns.
#   green                      all checks passed (exit 0)
#   red + failed jobs' logs    the last 60 lines of up to two failed jobs (exit 1)
#   pending: <checks>          still running after max-seconds (default 540): call again (exit 2)
set -euo pipefail
if shopt -q inherit_errexit 2>/dev/null; then shopt -s inherit_errexit; fi

pr="${1:-}"
max="${2:-540}"
[[ "$pr" =~ ^[0-9]+$ ]] || {
  echo "usage: ci-wait.sh <pr-number> [max-seconds]" >&2
  exit 64
}
[[ "$max" =~ ^[0-9]+$ ]] || {
  echo "max-seconds must be a number" >&2
  exit 64
}

deadline=$((SECONDS + max))
while :; do
  # gh exits non-zero while checks are pending or failed; the JSON is what counts
  json="$(gh pr checks "$pr" --json name,bucket,link 2>/dev/null)" || true
  if jq -e 'type == "array" and length > 0' >/dev/null 2>&1 <<<"$json"; then
    pending="$(jq -r '[.[] | select(.bucket == "pending") | .name] | join(", ")' <<<"$json")"
    if [ -z "$pending" ]; then
      failed="$(jq -r '.[] | select(.bucket == "fail" or .bucket == "cancel") | "\(.name)\t\(.link)"' <<<"$json")"
      if [ -z "$failed" ]; then
        echo green
        exit 0
      fi
      echo red
      shown=0
      while IFS=$'\t' read -r name link; do
        echo "- $name $link"
        job="${link##*/job/}"
        if [ "$shown" -lt 2 ] && [[ "$job" =~ ^[0-9]+$ ]]; then
          shown=$((shown + 1))
          gh run view --job "$job" --log-failed 2>&1 | tail -n 60 | cut -c1-300 || true
        fi
      done <<<"$failed"
      exit 1
    fi
  else
    pending="(no checks reported yet)"
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "pending: $pending"
    exit 2
  fi
  sleep 30
done
