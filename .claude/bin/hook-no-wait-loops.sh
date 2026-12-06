#!/usr/bin/env bash
# hook-no-wait-loops.sh: PreToolUse hook for Bash. Refuses the waiting patterns agents keep reaching for:
#   - pgrep loops (`pgrep -f lint.sh` matches the waiting shell's own command line, so the loop never ends);
#   - lint.sh or ci-wait.sh started with run_in_background (each check-in is then a full-context turn).
# Reads the hook JSON on stdin; exit 2 with a reason on stderr blocks the call, exit 0 lets it through.
set -euo pipefail
if shopt -q inherit_errexit 2>/dev/null; then shopt -s inherit_errexit; fi

input="$(cat)"
cmd="$(jq -r '.tool_input.command // ""' <<<"$input")"
bg="$(jq -r '.tool_input.run_in_background // false' <<<"$input")"

if [[ "$cmd" =~ (^|[^[:alnum:]_-])pgrep([[:space:]]|$) ]]; then
  echo "Blocked: no pgrep waits. Run ./lint.sh directly in the foreground (Bash timeout 600000), even while other worktrees lint; pgrep -f matches the waiting shell itself, so such loops never end." >&2
  exit 2
fi

if [[ "$bg" == "true" && "$cmd" =~ (lint\.sh|ci-wait\.sh) ]]; then
  echo "Blocked: run ./lint.sh and .claude/bin/ci-wait.sh in the foreground with Bash timeout 600000, output to a log file (log=\$(mktemp); ./lint.sh >\"\$log\" 2>&1 && echo LINT OK || tail -40 \"\$log\"), never with run_in_background." >&2
  exit 2
fi

exit 0
