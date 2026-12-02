---
name: audit-queue
description: List what remains in the audit fix plan without claiming work.
---

Read the newest `docs/audits/*-fix-plan.md` by mtime in the main checkout (parent of
`git rev-parse --path-format=absolute --git-common-dir`), or use `--plan PATH`.
If no `--plan` was supplied and the audits were folded into the rewrite queue, use [$rewrite-queue](../rewrite-queue/SKILL.md)
for its Audit fixes group. Otherwise report a missing plan.

Use only the plan. List open IDs with short titles, effort (small edit low, module and tests
medium, cross-module or trust boundary high), and unmet dependencies. Omit finished items.
Group live or undated claims, open PRs and unanswered decisions separately by ID.
Label claims at least six hours old as stale and subject to branch and PR checks before launch.
