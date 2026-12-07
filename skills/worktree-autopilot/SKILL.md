---
name: worktree-autopilot
description: >-
  Autonomous end-to-end feature delivery using Git worktrees and GitHub PRs.
  Use when the user asks to implement an independent feature, fix, or task in isolation
  (especially while another branch is in progress), or wants the full git lifecycle handled
  automatically: sync main, create a worktree under .worktrees/ on a new branch, implement
  and verify changes, proactively rebase and resolve merge conflicts, open a GitHub PR,
  auto squash-merge (waiting for CI checks), clean up the worktree and feature branch,
  and sync/switch back to latest main.
---

# Worktree Autopilot

Ship an independent change from latest `main` (default branch) inside `.worktrees/<slug>` without disturbing the primary working tree.

## Invariants

1. **Strict isolation**: All reads, edits, installs, builds, tests, commits, and pushes happen strictly inside `WORKTREE_PATH`. Never touch `MAIN_ROOT` or run `git stash` / `reset --hard` / `checkout -f` on it.
2. **Never bypass protections**: Never pass `--admin` to `gh pr merge` or ignore failing CI unless explicitly told by the user.
3. **Never pass `-d` / `--delete-branch` to `gh pr merge`** (conflicts with worktrees). Always merge with `gh pr merge <pr> --squash`, verify `state == "MERGED"`, then run `finish` from `MAIN_ROOT`.
4. **No premature cleanup**: Never remove the worktree or branch before PR state is confirmed `MERGED` (unless the user asks to abort).

## Helper Scripts

Resolve relative to this `SKILL.md`:
- **Windows**: [wt-flow.ps1](./scripts/wt-flow.ps1) — run with `powershell -NoProfile -ExecutionPolicy Bypass -File "<script>" ...` (or `pwsh` if installed).
- **macOS / Linux / Git Bash**: [wt-flow.sh](./scripts/wt-flow.sh) — run with `bash "<script>" ...`.

Subcommands (`WT` = script invocation above):
- `start`: `WT start -Branch "<branch>"` / `WT start "<branch>"` — verifies `git`+`gh`, ignores `.worktrees/` in `info/exclude`, fetches & safely syncs `BASE_BRANCH`, creates `WORKTREE_PATH` from `origin/<BASE_BRANCH>`. Outputs `MAIN_ROOT`, `BASE_BRANCH`, `BRANCH`, `WORKTREE_PATH`, `BASE_COMMIT`.
- `sync`: `WT sync -WorktreePath "<wt>"` / `WT sync "<wt>"` — fetches `origin/<BASE_BRANCH>` and rebases with `merge.conflictStyle=diff3`. Exit `0` (`UP_TO_DATE`/`REBASED`); exit `2` (`CONFLICT` + `CONFLICT_FILES`).
- `finish`: run from `MAIN_ROOT` (avoids Windows dir lock): `WT finish -Pr "<pr>" -WorktreePath "<wt>" -Branch "<branch>" -BaseBranch "<base>"` (bash: positional `<pr> <wt> <branch> [base] [--force]`). Re-verifies `MERGED`, deletes worktree + local/remote branch, safely switches/fast-forwards `BASE_BRANCH` if `MAIN_ROOT` is clean (or updates ref without switching if dirty).
- `abort`: run from `MAIN_ROOT`: `WT abort -WorktreePath "<wt>" -Branch "<branch>"` (bash: `<wt> <branch>`). Pass `-Force`/`--force` only with user confirmation to discard dirty/unmerged work.

---

## Workflow

### 1. Start Isolated Worktree
- Pick a concise ASCII kebab-case branch with conventional prefix (`feat/`, `fix/`, `refactor/`, `docs/`, `chore/`, `test/`).
- Run `start`. If `gh` is unauthenticated, stop and ask the user to run `gh auth login`. If the branch/dir exists, pick a unique suffix or inspect `git worktree list`.

### 2. Implement, Verify & Commit
- Do all task work inside `WORKTREE_PATH`. Run relevant verification (tests, typecheck, lint, build) and fix failures before committing.
- Inspect `git -C "<WORKTREE_PATH>" status` and `diff` (no stray files/secrets). If no changes exist, do not open an empty PR—inform the user and offer `abort`.
- Commit with Conventional Commits (`git -C "<WORKTREE_PATH>" add -A && git -C "<WORKTREE_PATH>" commit -m "<type>: <summary>"`).

### 3. Pre-Push Sync & Conflict Resolution Protocol
Run `sync` before pushing (and again whenever PR mergeability is `CONFLICTING` / merge fails due to conflicts):
- If `UP_TO_DATE` or `REBASED`: proceed (after `REBASED`, re-run verification before pushing).
- If exit `2` (`CONFLICT`): resolve automatically inside `WORKTREE_PATH` using the `diff3` markers (`<<<<<<<` upstream `origin/<base>` vs `|||||||` common ancestor vs `>>>>>>>` our rebased commit):
  1. Read every file in `CONFLICT_FILES` with full surrounding context to preserve **both** upstream changes and our task intent. For lockfiles (`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `Cargo.lock`, `go.sum`), regenerate with the package manager instead of hand-editing.
  2. Never blindly pick `--ours` or `--theirs` on semantic code conflicts. Verify zero remaining conflict markers (`git -C "<WORKTREE_PATH>" diff --check`).
  3. Stage resolved files (`git -C "<WORKTREE_PATH>" add <files>`), then run `GIT_EDITOR=true git -C "<WORKTREE_PATH>" rebase --continue` (PowerShell: `$env:GIT_EDITOR='true'; git -C "<WORKTREE_PATH>" rebase --continue`; repeat steps 1–3 if subsequent commits conflict).
  4. Re-run full verification suite after rebase finishes.
  5. **Escalation boundary**: Stop and run `git -C "<WORKTREE_PATH>" rebase --abort` only if upstream deleted/rewrote the same feature with ambiguous business intent, binary files conflict without a clear source of truth, or verification still fails after 2 fix attempts. Report conflicting files and reason to the user while keeping the worktree intact.

### 4. Push, Open PR, Wait for CI & Squash-Merge
1. Push: `git -C "<WORKTREE_PATH>" push -u origin "<BRANCH>"` (use `--force-with-lease` after a post-PR rebase).
2. Create PR (in `WORKTREE_PATH`):
   ```text
   gh pr create --base "<BASE_BRANCH>" --head "<BRANCH>" --title "<title>" --body "<Summary + Verification>"
   ```
   Capture `PR_NUMBER` and URL.
3. **CI checks**: wait ~5s for checks to register, then run `gh pr checks "<PR_NUMBER>"`.
   - If checks exist, run `gh pr checks "<PR_NUMBER>" --watch`. If none are configured, proceed.
   - On failure: inspect `gh run view <run-id> --log-failed`, fix in `WORKTREE_PATH`, verify locally, commit, push, and re-watch. If unresolvable automatically (missing secrets, infra flake, required human review), stop and report PR URL + failure details.
4. **Mergeability & Squash-Merge**:
   - Check `gh pr view "<PR_NUMBER>" --json mergeable,mergeStateStatus`.
   - If `mergeable == "CONFLICTING"` or `mergeStateStatus == "DIRTY"` (or `gh pr merge` fails with conflict/out-of-date): execute **Step 3** (`sync` + resolve + verify), push with `--force-with-lease`, re-wait CI checks, and retry merge (up to 3 conflict cycles; if `main` keeps racing, report to user).
   - Merge: `gh pr merge "<PR_NUMBER>" --squash`. If blocked by branch protection (e.g., required review), stop cleanly and report PR URL.
   - Verify `gh pr view "<PR_NUMBER>" --json state,mergeCommit,url` shows `state == "MERGED"` before proceeding.

### 5. Clean Up, Sync `main` & Report
- `cd` / `Set-Location` to `MAIN_ROOT` and run `finish` (if `finish` refuses due to disposable build artifacts left in `WORKTREE_PATH`, verify nothing valuable is untracked and re-run with `-Force`/`--force`).
- Report concisely:
  - **Changes & Verification**: what changed, conflicts resolved (if any), and checks passed.
  - **PR & Merge**: PR URL, `squash`, merge commit SHA.
  - **Git State**: cleanup status, active branch in `MAIN_ROOT`, and synced `BASE_BRANCH` commit SHA.
