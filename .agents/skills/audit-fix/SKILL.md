---
name: audit-fix
description: Ship independent items from a local audit fix plan with Codex workers sharing Claude's claims.
---

Use the [queue workflow](../../../.codex/queue/workflow.md), audit mode. Accept item IDs,
`--plan PATH`, `--max N`, `--refill`, and `--dry-run`. With no IDs, consider eligible items in
plan order. If no `--plan` was supplied and audits were folded into the rewrite queue and there is no audit plan, use
[$rewrite](../rewrite/SKILL.md) with the matching IDs or the Audit fixes group. Never recreate the folded plan.
