# Shared queue dispatch

1. **Find work.** Main is the parent of `git rev-parse --path-format=absolute --git-common-dir`.
   Use its `docs/queue/rewrite.md` or the newest `docs/audits/*-fix-plan.md` by mtime
   (`--plan` overrides). Check both queues and active audit plans for conflicts.
   Hash the files with `shasum -a 256` before reading them, using `-` for a missing
   file. Read queue headers, candidate rows and active rows. Start with named paths.
   Expand only ambiguous scopes with a targeted `rg`.
2. **Check eligibility.** Skip completed, blocked, unanswered and dependency-held rows.
   Verify dependencies are merged. Treat another claim under six hours old or without
   a timestamp, an existing local/remote branch, a worktree on the branch or an open PR
   as taken. Fetch origin once per wave. Batch branch, worktree and PR lookups; inspect
   changed paths only on potentially overlapping active branches and PRs. Drop items
   that share source files, dependencies or an explicit serialization rule with active
   work, using both declared scope and actual changes. Serialize shared workflow files,
   gateway grammar/error codes, spec tables, library conventions, lint and tool pins.
   Claude coordinators consult their own queue, so also defer items that overlap any
   unfinished item in the other queue that Claude could take. If a necessary lookup or
   scope is unclear, stop that launch. Report the reason for an ineligible explicit ID.
3. **Choose a wave.** Default one worker. Honor explicit `--max` within available slots.
   `--dry-run` previews the next wave and why requested IDs were skipped. Refill
   only with `--refill`. Before each launch apply the Codex usage gate in AGENTS.md.
   Stop launching on interruption or a hard limit. Release any unlaunched claims.
4. **Reserve.** After checking eligibility run `python3 .codex/queue/claim.py PLAN ID OLD SHA [OTHER_PLAN SHA]...`.
   It locks the same directories as Claude, verifies those snapshots, and prints your
   exact claim. On a changed snapshot or busy lock, inspect the delta and retry the
   selection. For a stale lock use the shared Claude Claims rule. Never keep locks
   during GitHub calls, worktree setup or worker runs. An expired claim is reclaimable
   only with no branch, worktree or PR. Tell the user when reclaiming. Refresh snapshots
   and recheck active scope before every additional claim, including claims in your wave.
5. **Launch.** Create the row's branch from fresh `origin/main` in an isolated worktree.
   Use the shared fallback naming in the relevant Claude skill if no branch is set.
   Spawn one `audit-fixer` or `rewrite-builder` per reserved row. Pass the worktree,
   branch, plan path, exact row, decision, phase or audit IDs, owned paths and required
   reviews. The worker stops before editing outside the assigned scope and hands back the
   pushed PR. Keep claims and cleanup with the coordinator. If setup or launch fails,
   restore the prior Status only if your exact claim still owns the cell.
6. **Finish.** Reuse worker evidence. Review inline per AGENTS.md and obtain any required
   independent PR sign-off. Update from main, run lint and wait for CI using
   `.claude/bin/ci-wait.sh` before merging. Recheck a changed PR head. For item-owned
   failures, resume the same worker on the same PR; otherwise report the blocker.
   Use `.claude/bin/plan-status.sh --expect REGEX PLAN ID STATUS` with an anchored,
   regex-escaped match of your exact claim. Record the verified PR state and date.
   Add rewrite follow-ups with `$rewrite-add`. Clean only your own completed worktree.
   Report merged and open PRs, blockers, and follow-ups. A refill starts at step 1.
