# Runbook

`Q` below means `node "<absolute path to this skill>/scripts/audit.mjs" "<absolute run directory>"`.
`WT` is the platform helper in [worktree-autopilot](../../worktree-autopilot/SKILL.md).
Use the installed path when the skills live elsewhere. Keep both paths available across worktree
removal. Run Q inside the indicated checkout. It reads the GitHub origin and refreshes the local
`origin/main` tracking ref. It never creates PRs or changes the working files.

## Baseline

Choose a **new** private directory with an existing parent, outside tracked code and disposable
checkouts, e.g. an ignored sibling of issue worktrees under `.worktrees/`. Reserve a different
directory for a detached audit checkout. Fetch main and run `git worktree add --detach "<audit>"
origin/main`. Only remove that exact clean disposable checkout after the final round. For each
refresh, update it with `git switch --detach origin/main` when clean. Compare `git rev-parse HEAD`
to Q's full `base` before testing. Keep artifacts out of the checkout.

```text
Q init 25
Q status
Q add Q1 P1 CLI "Cancel still writes" "src/export.ts, cancel export, file appears" "Unexpected output"
Q add Q2 P2 UI "Reset loses focus" "Tab to Reset, press Enter, focus moves to body" "Keyboard users lose position"
Q defer Q2 "Needs a browser fixture. Restore it and rerun keyboard tests."
Q resume Q2
```

`init` defaults to 200. Reuse the same directory for all rounds. Quote each field as one shell
argument. Use the user's language for evidence. `status` includes the next action, used slots
(including a reserved one), active PR, latest E2E result and SHA, queued issue and remaining IDs. `run.json` holds the
evidence. Keep sensitive data, personal paths and raw logs out of all fields.

## One PR

1. From the audit checkout, `Q refresh` and revalidate the selected issue. Use `Q dismiss Q1
   "Already resolved upstream in <sha>, regression test passes"` only when evidence warrants it.
2. Run `WT start`. In that worktree implement, test, commit and `WT sync`. If main advanced,
   refresh the run and retest. `Q reserve Q1 "Before failing, after passing, command + result"`
   records the clean branch and commit, rejects empty/stale work, and consumes one slot.
3. Push and open exactly one PR as authorized, then `Q pr 123`. Q queries GitHub directly
   and checks repository, base, branch and commit. Recheck using the same number after
   any interruption. If a rebase or CI fix changes the head, `Q refresh` and
   `Q revise "New verification"` from the clean updated worktree before pushing again.
   Use `Q pr 123 "Waiting for a required review"` to retain a blocker in the report.
   Revising the verified head clears the prior PR evidence. Never overwrite another contributor's work.
4. Follow WT's CI and merge protocol. Confirm the checked head is unchanged. Record the
   outcome using `Q pr 123 "CI passed, run <id>"` or evidence explaining why no checks apply.
   A closed unmerged PR is deferred and still counted. For a merged PR, finish cleanup
   only after confirming the recorded branch, worktree and head still match.
5. Return to the audit checkout, run `Q refresh`, then update the detached checkout as above.
   The run credits a fix only if the merge commit is in fetched main. If main has yet to
   reflect the merge, retry refresh after checking GitHub. Preserve the record if history
   changed and incorporation cannot be established.

## Regression and reports

```text
Q refresh
Q e2e pass "project E2E command" "124 passed, 0 skipped on Linux"
Q review "Reviewed changed flows, empty states and keyboard navigation. No new issues."
Q report
```

Run the real commands before recording outcomes. `e2e` and `review` require the clean
current main SHA. Report every failed, flaky, skipped or blocked flow. Use `fail` for failed
runs or `blocked` when required coverage is unavailable. Add newly confirmed findings
before ending a round. If tests generate tracked artifacts, preserve the logs elsewhere
and use a clean checkout of that same tested SHA to record results. The journal binds
the attestation to a commit. It does not execute or independently validate test output.

`report` regenerates `resolved.md` and `unresolved.md` in the run directory, even offline
or during a block. `next=complete` requires current passing E2E and a subsequent review
with no outstanding findings. A report alone never certifies production readiness.

## Recovery

- After interruption, inspect `Q status`, the worktree and `gh pr list --head "<branch>"
  --state all`. If creation was interrupted, reconcile the exact remote head before
  retrying. Reuse the reservation and any existing PR. Never release an uncertain slot.
- Failed network calls and mismatched evidence leave the previous state intact. Retry
  the failed step after resolving the cause. If a process died while holding `run.lock`,
  verify the recorded PID and that no writer is active before removing only that stale
  lock. Preserve the last `run.json`. Do not edit its counters.
- For missing access, a human review, unresolved conflict or failed checks, retain the
  checkout and evidence. Defer queued findings with risk and the next action. For a
  reserved/open PR, keep it active, link it in the handoff and do not start a second PR.
  If the limit is exhausted, finish verification and report without creating more PRs.
