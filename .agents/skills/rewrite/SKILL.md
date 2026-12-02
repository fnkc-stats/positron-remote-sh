---
name: rewrite
description: Build and ship ready rewrite queue tasks with Codex workers sharing Claude's claims.
---

Use the [queue workflow](../../../.codex/queue/workflow.md), rewrite mode. Accept task IDs,
`--max N`, `--refill`, and `--dry-run`. With no IDs, follow queue priority and file order.
If the queue is missing, point to [$rewrite-add](../rewrite-add/SKILL.md).
