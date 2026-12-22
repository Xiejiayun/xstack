---
name: quality-autopilot
description: >-
  Audit a GitHub repository's latest main, rank issues by severity, deliver authorized fixes
  one PR at a time with worktree-autopilot, and repeat E2E and review. Resume interrupted
  runs under a shared PR limit and produce resolved and outstanding Markdown reports.
  Use for iterative quality reviews (持续审核、逐项修复、合并和端到端回归).
  Use worktree-autopilot directly for a single known change.
---

# Quality Autopilot

Use [worktree-autopilot](../worktree-autopilot/SKILL.md) for the lifecycle of **each** PR.
Read it and the target repository's instructions first. If installed separately, locate the
sibling skill by name. Require Git, Node.js 20+, and authenticated `gh` for delivery.
Separate the requested outcome from examples. If asked only to design a skill or plan,
deliver that artifact without executing a sweep. For a review without delivery permission
use `init 0` and produce local reports. For a PR without merge permission, keep it open
after checks. Running a journal command grants no permission to publish or merge.

## Start or resume

1. Confirm GitHub origin, branch `main`, scope and safe test environments. For delivery, check
   the intended identity and `gh repo view --json nameWithOwner,viewerPermission` before writing.
   Use disposable data and local services. Keep work isolated and preserve user edits.
2. Follow [the runbook](references/runbook.md) for the exact journal commands and recovery.
   Start one durable run outside disposable worktrees or resume its existing directory with
   `status`. Share its path. Use the user's smaller PR limit if given. **200 is a hard maximum
   for the whole run**, including closed PRs, replacements, and any publication PRs.
   Rechecks and new commits on the same PR use no extra slots. Never start a new run to reset it.
   Stop when the evidence supports completion, even if most slots remain.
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
with the reason, risk and precise next action. Keep coverage gaps visible. Share the triage
and expected PR count before publishing. Group one root cause, all affected platforms,
related tests and docs in a single PR. Re-evaluate the queue after every merge.

## Deliver one issue

1. Use `WT start` on a fresh branch from `origin/main`. Add a regression case, show it fails
   for the expected reason, implement the smallest complete fix and rerun relevant checks.
   Inspect the diff, commit, run `WT sync` and handle conflicts via the sibling skill.
   If main moved, `refresh`, re-evaluate and rerun verification before recording the new head.
2. With a clean verified branch, `reserve` **before** pushing and creating the PR. Capture its
   number immediately with `pr`. Default to a draft. Include severity, evidence,
   impact, fix and test results. Confirm the remote head matches the verified local commit.
   Wait for checks, fix failures on the same PR, and `revise` after each new verified head.
   A missing, ambiguous or cancelled required check is a blocker. Check branch protections,
   mergeability and required approvals. When authorized, mark ready, recheck CI and merge
   with the allowed strategy and `--match-head-commit`. Never bypass checks or pass `--delete-branch`.
3. Re-read `pr` with CI evidence. Only after GitHub confirms `MERGED` for this exact change,
   use `WT finish` for that worktree. `refresh` and verify that the merge is in fetched main
   before counting it resolved or starting another PR. Recheck the original reproduction on
   integrated main and describe the verified fix with `solution`. Preserve unmerged work.
   If blocked mid-delivery, reconcile that PR first. Report the blocker without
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
cleanup status and next steps. Show created, reserved and merged counts separately. Publish
reports in a PR only when requested and within budget. Keep local reports current after
publication without opening a follow-up PR just to record the publication itself.
