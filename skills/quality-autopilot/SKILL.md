---
name: quality-autopilot
description: >-
  Audit the latest GitHub main branch, rank reproducible quality issues, deliver one fix per PR
  through worktree-autopilot, then repeat E2E and review on refreshed main with a bounded PR
  budget and separate resolved and outstanding Markdown reports. Use for iterative repository
  quality sweeps (持续审核、逐项修复、合并和回归测试), including resuming an interrupted sweep.
  For a single known change use worktree-autopilot directly.
---

# Quality Autopilot

Use [worktree-autopilot](../worktree-autopilot/SKILL.md) for the lifecycle of **each** PR.
Read it and the target repository's instructions first. If installed separately, locate the
sibling skill by name. Require Git, Node.js 20+, and authenticated `gh` for delivery.
Stay within the requested scope. A review request alone grants no permission to publish or
merge. In review-only work, deliver evidence and reports without opening or merging PRs.

## Start or resume

1. Confirm the target GitHub origin, branch `main`, user scope, write access (`gh repo view
   --json nameWithOwner,viewerPermission`), and which test environments are safe. Use disposable
   data and local services. Keep all repository work in isolated worktrees. Preserve user edits.
2. Follow [the runbook](references/runbook.md) for the exact journal commands and recovery.
   Start one durable run outside disposable worktrees or resume its existing directory with
   `status`. Share its path. Use the user's smaller PR limit if given. **200 is a hard maximum
   for the whole run**, including closed PRs, replacements, and any publication PRs.
   Rechecks and new commits on the same PR use no extra slots. Never start a new run to reset it.
3. Fetch before reading code. Use a detached audit checkout of the recorded `origin/main`
   commit for baseline tests and repeat reviews. Compare the inputs, supported environments,
   workflows and public contracts against actual behavior. Record what was tested and skipped.

## Find and triage

Exercise actual user journeys and inspect the implementation and tests behind them.
Use [the review guide](references/review.md) to choose UI, interaction, functionality,
performance and maintainability checks suited to the product. Keep evidence of expected and
actual behavior, a reproducer, file or flow, and user impact. Merge duplicate symptoms of the
same cause. Do not file preferences as defects.

| Severity | Impact |
| --- | --- |
| P0 | Data loss, destructive behavior, or widespread outage. Contain first. |
| P1 | Core flow broken, incorrect result or blocking regression with no reasonable workaround. |
| P2 | Reproducible degraded behavior, accessibility barrier, or measurable slowdown with a workaround. |
| P3 | Bounded polish or maintainability defect with a concrete user or developer cost. |

Use `add` for confirmed findings. Select the highest severity first. Reproduce on refreshed
main before editing. If already fixed upstream, `dismiss` with evidence. If blocked, `defer`
with the reason, risk and precise next action. Keep coverage gaps visible.

## Deliver one issue

1. Use `WT start` on a fresh branch from `origin/main`. Add a regression case, show it fails
   for the expected reason, implement the smallest complete fix and rerun relevant checks.
   Inspect the diff, commit, run `WT sync` and handle conflicts via the sibling skill.
   If main moved, `refresh`, re-evaluate and rerun verification before recording the new head.
2. With a clean verified branch, `reserve` **before** pushing and creating the PR. Capture its
   number immediately with `pr`. Follow repository templates and include severity, evidence,
   impact, fix and test results. Confirm the remote head matches the verified local commit.
   Wait for checks, fix failures on the same PR, and `revise` after each new verified head.
   A missing, ambiguous or cancelled required check is a blocker. Check branch protections,
   mergeability and required approvals. When authorized, merge the verified head with the
   allowed strategy and `--match-head-commit`. Never bypass checks or pass `--delete-branch`.
3. Re-read `pr` with CI evidence. Only after GitHub confirms `MERGED` for this exact change,
   use `WT finish` for that worktree. `refresh` and verify that the merge is in fetched main
   before counting it resolved or starting another PR. Preserve any worktree with unmerged
   work. If blocked mid-delivery, reconcile that PR first. Report the blocker without
   creating a parallel PR or claiming success.

## Repeat and deliver

When the actionable queue drains, or the limit is reached, fetch main again. Run the full
applicable E2E suite on the exact clean commit, inspect failures and repeat the review,
including adjacent flows and recent upstream changes. Record `e2e` and `review`. Add new
findings and resume the one-at-a-time loop while budget remains. If main moves during checks,
refresh the audit checkout and repeat on the new commit.

Finish when a fresh passing round and review leave no confirmed work, or report a bounded
stop for the cap, missing authorization, unavailable environment or irreducible blocker.
Record any remaining actionable findings and risks. Run `report` even on partial completion.
Deliver links to both Markdown files, tested SHA, scope and omissions, PR use, merge evidence,
cleanup status and next steps. Do not equate local fixes, queued merges, or skipped tests
with verified delivery. Publish reports in a PR only when requested and within budget.
