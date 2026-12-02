---
name: rewrite
description: Run /rewrite or $rewrite to ship eligible queue tasks with Codex workers sharing Claude's claims.
---

A bare `/rewrite` or `$rewrite` picks the first eligible task in queue priority order,
claims it, and launches one `rewrite-builder`. Track that task through its final recorded
status without refilling. If all tasks are taken or ineligible, report why.

Use the [shared queue workflow](../../../.codex/queue/workflow.md), rewrite mode, for
eligibility, claims, the Codex usage gate, and delivery. Accept task IDs, `--max N`,
`--refill`, and `--dry-run`. If the queue is missing, point to [$rewrite-add](../rewrite-add/SKILL.md).
