---
name: worktree-autopilot
description: >-
  Autonomous end-to-end feature delivery using Git worktrees and GitHub PRs.
  Use when the user asks to implement an independent feature, fix, or task in isolation
  (especially while another branch is in progress), wants parallel subagent delivery, or
  wants the full Git/PR lifecycle handled automatically: sync base branch, create an isolated
  worktree under .worktrees/ on a new branch, implement and verify changes, proactively rebase
  and resolve merge conflicts, open a GitHub PR (with optional review-only stop), wait for CI
  checks without terminal spam, merge with the repo's allowed strategy, clean up the worktree
  and branches, and non-disruptively sync local main.
---

# Worktree Autopilot

Ship an independent change from latest `main` (or repo default branch) inside `.worktrees/<slug>` without disturbing the primary working tree.

## Invariants

1. **Strict isolation**: All reads, edits, installs, builds, tests, commits, and pushes happen strictly inside `WORKTREE_PATH`. Never touch `MAIN_ROOT`, switch its active branch unexpectedly, or run `git stash` / `reset --hard` / `checkout -f` on it.
2. **Never bypass protections**: Never pass `--admin` to `gh pr merge` or ignore failing CI unless explicitly told by the user.
3. **Never pass `-d` / `--delete-branch` to `gh pr merge`** (conflicts with checked-out worktrees). Merge first (`--<RECOMMENDED_MERGE>`), verify `state == "MERGED"`, then run `finish` from `MAIN_ROOT`.
4. **No premature cleanup**: Never remove the worktree or branch before PR state is confirmed `MERGED` (unless the user asks to abort, or asks for **Review-Only Mode** where the PR stays open).
5. **Check the cleanup target.** Match the worktree to its branch and the merged PR to the repository, base, branch and local head. Preserve newer commits on reused branches. Force flags never override these checks. Remote deletion uses a lease on the verified commit.

## Execution Modes

- **Full Autopilot (default)**: Create worktree -> implement & verify -> rebase/resolve -> push & open PR -> wait for CI -> merge -> `finish` cleanup.
- **Review-Only Mode**: When the user asks to open a PR for review without merging, stop after CI passes (Step 4.3), report `PR_URL` + `WORKTREE_PATH`, and leave the worktree intact. Later, run `cleanup` once merged.
- **Subagent / Parallel Mode**: In hosts supporting subagents, you may delegate an entire isolated task (Steps 1–5 on a unique branch) to a background subagent to keep the main conversation context clean or ship multiple independent tasks in parallel.

## Helper Scripts

Resolve relative to this `SKILL.md`:
- **Windows**: [wt-flow.ps1](./scripts/wt-flow.ps1) — `pwsh -NoProfile -ExecutionPolicy Bypass -File "<script>" ...` (or `powershell`).
- **macOS / Linux / Git Bash**: [wt-flow.sh](./scripts/wt-flow.sh) — `bash "<script>" ...`.

Subcommands (`WT` = script invocation above; both scripts accept named flags or positional args):
- `preflight`: `WT preflight [-BaseBranch "<base>"]` — verifies `git` + `gh` auth, ensures `.worktrees/` is ignored in `.git/info/exclude`, and outputs repo capabilities (`MAIN_ROOT`, `BASE_BRANCH`, `RECOMMENDED_MERGE`, `HAS_WORKFLOWS`, `PR_TEMPLATE`, `HAS_SUBMODULES`, `ENV_FILES_IN_MAIN`).
- `start`: `WT start -Branch "<branch>" [-CopyEnv] [-InitSubmodules]` (bash: `start "<branch>" [--copy-env] [--init-submodules]`) — fetches & safely updates `BASE_BRANCH`, creates `WORKTREE_PATH` (`core.longpaths=true`) from `origin/<BASE_BRANCH>`, optionally copies untracked `.env*` files from `MAIN_ROOT` and initializes submodules. Outputs `MAIN_ROOT`, `BASE_BRANCH`, `BRANCH`, `WORKTREE_PATH`, `BASE_COMMIT`, `RECOMMENDED_MERGE`, `HAS_WORKFLOWS`, `PR_TEMPLATE`, `HAS_SUBMODULES`, `ENV_FILES_IN_MAIN`.
- `sync`: `WT sync -WorktreePath "<wt>"` (bash: `sync "<wt>"`) — fetches `origin/<BASE_BRANCH>` and rebases with `merge.conflictStyle=diff3`. Exit `0` (`UP_TO_DATE` / `REBASED`); exit `2` (`CONFLICT` + `;`-separated `CONFLICT_FILES`).
- `continue`: `WT continue -WorktreePath "<wt>"` (bash: `continue "<wt>"`) — verifies zero unmerged files and zero leftover conflict markers, then runs non-interactive `git rebase --continue`. Exit `0` (`REBASED`) or exit `2` (`CONFLICT` + next `CONFLICT_FILES`).
- `wait-ci`: `WT wait-ci -Pr "<pr>"` (bash: `wait-ci "<pr>" [--timeout 1800] [--poll 10] [--grace 20]`) — quietly polls `gh pr checks` without `--watch` output spam, applying a registration grace window when `.github/workflows` exists. Exit `0` (`CI_STATUS=PASS` or `NO_CHECKS`), exit `3` (`CI_STATUS=FAIL` + `FAILED_CHECKS` + `FAILED_RUN_IDS`), exit `4` (`CI_STATUS=TIMEOUT`). Unknown or inconsistent results return exit `1` and block merging. The timeout covers check registration and polling.
- `finish`: run from `MAIN_ROOT`: `WT finish -Pr "<pr>" -WorktreePath "<wt>" -Branch "<branch>" [-SwitchToBase] [-Force]` (bash: `finish "<pr>" "<wt>" "<branch>" [--switch-to-base] [--force]`). Re-verifies `MERGED`, stops `fsmonitor` locks, removes worktree + local/remote branch, and updates `BASE_BRANCH` non-disruptively (fast-forwards if `MAIN_ROOT` is already on clean `BASE_BRANCH`; otherwise updates local `BASE_BRANCH` ref in background without switching the user's active branch unless `-SwitchToBase`/`--switch-to-base` is passed).
- `abort`: run from `MAIN_ROOT`: `WT abort -WorktreePath "<wt>" -Branch "<branch>" [-IncludeRemote] [-Force]` (bash: `abort "<wt>" "<branch>" [--include-remote] [--force]`). Pass `-IncludeRemote`/`--include-remote` to also close an open PR and delete the remote branch; pass `-Force`/`--force` only with user confirmation to discard dirty/unmerged work.
- `cleanup`: run from `MAIN_ROOT`: `WT cleanup [-Force]` — scans `.worktrees/*` and automatically removes any clean worktrees whose GitHub PRs are already `MERGED`.

---

## Workflow

### 1. Start Isolated Worktree
- Pick a concise ASCII kebab-case branch with conventional prefix (`feat/`, `fix/`, `refactor/`, `docs/`, `chore/`, `test/`).
- Run `start` (pass `-CopyEnv`/`--copy-env` if tests/builds require local `.env*` secrets from `MAIN_ROOT`, or `-InitSubmodules`/`--init-submodules` when submodules are needed).
- If `gh` is unauthenticated, stop and ask the user to run `gh auth login`. If `ENV_FILES_IN_MAIN` or `HAS_SUBMODULES=true` is reported after starting without those flags and verification needs them, copy/init inside `WORKTREE_PATH` before testing.

### 2. Implement, Verify & Commit
- Perform all edits, dependency installs, builds, and tests strictly inside `WORKTREE_PATH`. Fix any failures before committing.
- Inspect `git -C "<WORKTREE_PATH>" status` and `diff` (ensure no stray build artifacts or `.env` secrets are staged). If no changes exist, do not open an empty PR—inform the user and run `abort`.
- Commit with Conventional Commits (`git -C "<WORKTREE_PATH>" add -A && git -C "<WORKTREE_PATH>" commit -m "<type>: <summary>"`).

### 3. Pre-Push Sync & Conflict Resolution Protocol
Run `sync` before pushing (and again whenever PR mergeability is `CONFLICTING` / merge fails due to conflicts):
- If `UP_TO_DATE` or `REBASED`: proceed (after `REBASED`, re-run verification before pushing).
- If exit `2` (`CONFLICT`): resolve automatically inside `WORKTREE_PATH` using `diff3` markers (`<<<<<<<` upstream `origin/<base>` vs `|||||||` common ancestor vs `>>>>>>>` our rebased commit):
  1. Read every file in `CONFLICT_FILES` with surrounding context to preserve **both** upstream changes and our task intent. For lockfiles (`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `Cargo.lock`, `go.sum`), regenerate with the package manager instead of hand-editing.
  2. Never blindly pick `--ours` or `--theirs` on semantic code conflicts.
  3. Stage resolved files (`git -C "<WORKTREE_PATH>" add <files>`), then run `WT continue -WorktreePath "<WORKTREE_PATH>"` (repeat steps 1–3 if exit `2` reports subsequent commit conflicts).
  4. Re-run the verification suite once `SYNC_STATUS=REBASED`.
  5. **Escalation boundary**: Stop and run `git -C "<WORKTREE_PATH>" rebase --abort` only if upstream deleted/rewrote the same feature with ambiguous business intent, binary files conflict without a clear source of truth, or verification still fails after 2 fix attempts. Report conflicting files and reason to the user while keeping the worktree intact.

### 4. Push, Open PR, Wait for CI & Merge
1. Push: `git -C "<WORKTREE_PATH>" push -u origin "<BRANCH>"` (use `--force-with-lease` after a post-PR rebase).
2. Create PR (in `WORKTREE_PATH`). If `PR_TEMPLATE` was reported by `start`, read `<WORKTREE_PATH>/<PR_TEMPLATE>` and follow its sections; otherwise include Summary + Verification:
   ```text
   gh pr create --base "<BASE_BRANCH>" --head "<BRANCH>" --title "<title>" --body "<body>"
   ```
   Capture `PR_NUMBER` and URL.
3. **CI checks**: Run `WT wait-ci -Pr "<PR_NUMBER>"`.
   - Exit `0` (`PASS` or `NO_CHECKS`): proceed (if in **Review-Only Mode**, stop here and report `PR_URL` + `WORKTREE_PATH`).
   - Exit `3` (`FAIL`): inspect failed logs via `gh run view <id> --log-failed` (using `FAILED_RUN_IDS`), fix in `WORKTREE_PATH`, verify locally, commit, push, and re-run `wait-ci`. If unresolvable automatically (missing secrets, infra outage, external check), stop and report `PR_URL` + failure details.
   - Exit `4` (`TIMEOUT`): report pending checks and `PR_URL` to the user without deleting the worktree.
4. **Mergeability & Merge**:
   - Check `gh pr view "<PR_NUMBER>" --json mergeable,mergeStateStatus,reviewDecision`.
   - If `mergeable == "CONFLICTING"` or `mergeStateStatus == "DIRTY"` (or `gh pr merge` fails due to conflict/out-of-date): execute **Step 3** (`sync` + `continue` + verify), push with `--force-with-lease`, re-run `wait-ci`, and retry merge (up to 3 conflict cycles).
   - Merge using `RECOMMENDED_MERGE` from `start` (`squash` -> `--squash`, `rebase` -> `--rebase`, `merge` -> `--merge`):
     ```text
     gh pr merge "<PR_NUMBER>" --<RECOMMENDED_MERGE>
     ```
     If blocked by branch protection (e.g., `reviewDecision == "REVIEW_REQUIRED"`), stop cleanly and report `PR_URL` (user can run `WT cleanup` after manual merge).
   - Verify `gh pr view "<PR_NUMBER>" --json state,mergeCommit,url` shows `state == "MERGED"` before proceeding.

### 5. Clean Up, Sync `main` & Report
- `cd` / `Set-Location` to `MAIN_ROOT` and run `finish` (pass `-SwitchToBase`/`--switch-to-base` only if the user explicitly asked to switch their primary checkout to `BASE_BRANCH`; if `finish` refuses due to disposable untracked build/env artifacts in `WORKTREE_PATH`, verify nothing valuable is untracked and re-run with `-Force`/`--force`).
- Report concisely:
  - **Changes & Verification**: what changed, conflicts resolved (if any), and checks passed.
  - **PR & Merge**: PR URL, merge strategy used, merge commit SHA.
  - **Git State**: cleanup status, active branch preserved in `MAIN_ROOT`, and synced `BASE_BRANCH` commit SHA.
