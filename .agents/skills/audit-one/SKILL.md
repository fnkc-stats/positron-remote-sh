---
name: audit-one
description: Claim and ship one audit-plan item alongside Claude. Accept an item ID or pick the next eligible item.
---

Use the [audit-fix skill](../audit-fix/SKILL.md) with one worker, one item, and no refill.
A bare invocation or `next` selects the first eligible item. A pasted issue must uniquely
identify a row. If the requested item is taken, blocked or ambiguous, report the reason.
When the audit is folded into the rewrite queue, apply the same one-item limit there.
