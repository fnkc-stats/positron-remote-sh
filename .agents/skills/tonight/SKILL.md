---
name: tonight
description: Inspect the existing Claude night run or change its next-run controls on request.
---

Use `.claude/night` in the main checkout (parent of
`git rev-parse --path-format=absolute --git-common-dir`).

- Default: run `/usr/bin/python3 .claude/night/night.py tonight` from main.
- `last`: read `.claude/night/last.md`. Summarize PRs, follow-ups and skips.
- Explicit `skip` / `unskip`: create / remove the existing `.claude/night/skip` runtime marker.
- Explicit `only <command>`: store the literal command for the Claude runner in `.claude/night/only`.
  Preserve its slash-command syntax.

After a control change, run the default status command. Reply in two lines. Use the existing
night job and runtime controls. No Codex worker or scheduler is needed.
