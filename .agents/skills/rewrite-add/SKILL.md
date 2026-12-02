---
name: rewrite-add
description: Add, split or reorder tasks in the shared rewrite queue for Claude and Codex.
---

Use the [shared queue format](../../../.claude/skills/rewrite/SKILL.md#queue-format) in the main
checkout (parent of `git rev-parse --path-format=absolute --git-common-dir`).
Accept task text, `--after R2,R4`, `--group NAME`, and `--user`. If missing, seed
`docs/queue/rewrite.md` from the phases and dependencies in `docs/plan.md`.

Size each row for one PR. Include phase, spec rows, owned paths, tests and required reviews.
Infer dependencies from phase order and file overlap when omitted. Put decisions and host
steps under Needs the user. Reuse an existing row if it covers the same change.

Acquire `docs/queue/.queue.lock` with `mkdir` in the main checkout, reread and edit before releasing.
Allocate the next free R number and a unique branch. Split only an unclaimed open row with no
branch, worktree or PR: use suffixes, chain the parts and redirect dependents to the last part.
Preserve claimed and PR-backed rows and honor their dependencies when reordering.
Report IDs, branches, dependencies and readiness. No worker launch.
