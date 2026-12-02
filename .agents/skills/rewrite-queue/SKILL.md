---
name: rewrite-queue
description: Show ready and waiting rewrite tasks from the shared queue without claiming them.
---

Read `docs/queue/rewrite.md` once in the main checkout (parent of
`git rev-parse --path-format=absolute --git-common-dir`). Missing → point to `$rewrite-add`.

Use only the queue. Omit finished rows and list ready items separately from those with an
unmerged `After` ID. Give each ID, short title and effort (S low, M medium, L high).
Group live or undated claims, open PRs, blocked tasks and unanswered user tasks by ID.
Label claims at least six hours old as stale and subject to branch and PR checks before launch.
