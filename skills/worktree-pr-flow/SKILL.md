---
name: worktree-pr-flow
description: >-
  End-to-end isolated feature development workflow using Git worktrees and GitHub PRs.
  Use when the user asks to implement an independent feature, fix, or task in isolation
  (especially while another branch is in progress), or wants the full git lifecycle handled
  automatically: sync main, create a worktree under .worktrees/ on a new branch, implement
  and verify changes, open a GitHub PR, auto squash-merge (waiting for CI checks if any),
  clean up the worktree and feature branch, and sync/switch back to latest main.
---

# Worktree PR Flow

Implement an independent task from the latest `main` (or repository default branch) inside an isolated Git worktree under `.worktrees/`, ship it via a GitHub PR with automatic squash-merge, clean up the worktree and feature branch, and keep local `main` up to date — without disturbing any in-progress work on the current branch.

## Hard Rules

1. **Never touch the primary working tree for feature edits.** All code edits, builds, tests, staging, commits, and pushes MUST happen inside the newly created `.worktrees/<dir-slug>` directory.
2. **Never discard or overwrite uncommitted changes** in the primary repository. Never run `git stash`, `git reset --hard`, or `git checkout -f` on the primary working tree.
3. **Never bypass failing CI checks or branch protection rules** (never pass `--admin` to `gh pr merge` unless the user explicitly instructs you to).
4. **Never pass `-d` / `--delete-branch` to `gh pr merge`** when working from a worktree (it attempts local branch checkout/deletion and conflicts with worktrees). Always merge with `gh pr merge <pr> --squash`, verify the PR state is `MERGED`, then run the cleanup step from the primary repo root.
5. **Never delete the worktree or local branch until the PR is confirmed `MERGED`** (unless the user explicitly asks to abort/discard the task).

## Helper Scripts

This skill bundles identical cross-platform helper scripts for deterministic Git/worktree operations:

- **Windows (PowerShell)**: [wt-flow.ps1](./scripts/wt-flow.ps1)
- **macOS / Linux / Git Bash**: [wt-flow.sh](./scripts/wt-flow.sh)

Use the script matching the current shell environment (resolve its path relative to this `SKILL.md` file). If running commands manually instead of via the helper script, follow the exact equivalents in each step.

---

## Workflow

### Step 1: Preflight & Create Isolated Worktree

1. Derive a concise ASCII kebab-case branch name from the user's requirement using a conventional prefix (`feat/`, `fix/`, `refactor/`, `docs/`, `chore/`, `test/`), e.g. `feat/add-rate-limiter` or `fix/oauth-timeout`.
2. Run the `start` helper from the repository (works even if your current shell is already inside another worktree):
   - **Windows (PowerShell)**:
     ```powershell
     pwsh -NoProfile -File "<skill-dir>/scripts/wt-flow.ps1" start -Branch "<branch-name>"
     ```
   - **macOS / Linux / Git Bash**:
     ```bash
     bash "<skill-dir>/scripts/wt-flow.sh" start "<branch-name>"
     ```
3. What `start` does automatically:
   - Verifies Git repo, resolves primary repo root (`MAIN_ROOT`), verifies `gh auth status`, and detects the default base branch (`BASE_BRANCH`, typically `main`).
   - Ensures `.worktrees/` is ignored (adds `.worktrees/` to `$GIT_COMMON_DIR/info/exclude` if not already ignored in `.gitignore`, avoiding dirty diffs on the primary branch).
   - Runs `git fetch origin <base-branch>` and safely fast-forwards local `<base-branch>` when possible without disturbing dirty worktrees.
   - Prunes stale worktrees and creates `<MAIN_ROOT>/.worktrees/<dir-slug>` on `<branch-name>` starting from `origin/<base-branch>`.
   - Prints `MAIN_ROOT`, `BASE_BRANCH`, `BRANCH`, `WORKTREE_PATH`, and `BASE_COMMIT`.
4. **Preflight failure handling**:
   - If `gh` is missing or not logged in, stop immediately and tell the user to run `gh auth login`.
   - If the branch or worktree path already exists, pick a unique branch suffix or inspect `git worktree list` first.

### Step 2: Implement, Verify, and Commit in the Worktree

1. Perform **all** file reads/edits for the task strictly inside `WORKTREE_PATH`.
2. If tests/builds require installing dependencies or local setup inside `WORKTREE_PATH`, do so only within `WORKTREE_PATH` (never mutate `MAIN_ROOT`).
3. Run the repository's relevant verification commands (unit tests, typecheck, lint, build) inside `WORKTREE_PATH`. Fix any failures before committing.
4. Review changes before staging:
   ```bash
   git -C "<WORKTREE_PATH>" status
   git -C "<WORKTREE_PATH>" diff
   ```
   - Ensure no temporary files, secrets, or unrelated edits are present.
   - If there are **no changes** to commit, do not create an empty PR; inform the user and offer to clean up with `abort`.
5. Stage and commit using a clear Conventional Commit message:
   ```bash
   git -C "<WORKTREE_PATH>" add -A
   git -C "<WORKTREE_PATH>" commit -m "<type>: <concise summary>"
   ```

### Step 3: Push, Open PR, Wait for CI, and Squash-Merge

1. Push the feature branch to `origin`:
   ```bash
   git -C "<WORKTREE_PATH>" push -u origin "<BRANCH>"
   ```
2. Open a GitHub Pull Request targeting `BASE_BRANCH`:
   ```bash
   gh pr create --base "<BASE_BRANCH>" --head "<BRANCH>" \
     --title "<concise PR title>" \
     --body "## Summary\n- <key change 1>\n- <key change 2>\n\n## Verification\n- <tests/checks run and results>"
   ```
   (Run with working directory set to `WORKTREE_PATH`, or pass `-R <owner>/<repo>`.) Capture the PR URL and PR number (`PR_NUMBER`).
3. **Check and wait for CI status checks (if any)**:
   - Wait ~5 seconds for GitHub Actions / status checks to register, then inspect checks:
     ```bash
     gh pr checks "<PR_NUMBER>"
     ```
   - If checks are reported (pending or running), watch them until completion:
     ```bash
     gh pr checks "<PR_NUMBER>" --watch
     ```
   - If `gh pr checks` reports no checks configured for the PR, proceed directly to merge.
   - **If any check fails**:
     1. Inspect failed logs (`gh run view <run-id> --log-failed`).
     2. Fix the root cause inside `WORKTREE_PATH`, re-run local verification, commit, and `git -C "<WORKTREE_PATH>" push`.
     3. Re-run `gh pr checks "<PR_NUMBER>" --watch`.
     4. If the failure cannot be resolved automatically (e.g., missing secrets, flaky external service, or human review required), **stop**, keep the PR and worktree intact, and report the PR URL and failure details to the user.
4. **Squash-merge the PR**:
   ```bash
   gh pr merge "<PR_NUMBER>" --squash
   ```
   - **If merge fails due to conflicts** (e.g., `main` updated concurrently):
     1. Inside `WORKTREE_PATH`: `git fetch origin "<BASE_BRANCH>"` then `git rebase "origin/<BASE_BRANCH>"`.
     2. Resolve conflicts cleanly, re-run verification, push with `git push --force-with-lease`.
     3. Wait for checks (`gh pr checks "<PR_NUMBER>" --watch`) if configured, then retry `gh pr merge "<PR_NUMBER>" --squash`.
   - **If merge is blocked by branch protection** (e.g., required approving review):
     - Stop without bypassing protections, keep the PR open, and inform the user with the PR URL.
   - Confirm the PR is merged:
     ```bash
     gh pr view "<PR_NUMBER>" --json state,mergeCommit,url
     ```
     Proceed to Step 4 **only** when `state` is `"MERGED"`.

### Step 4: Clean Up Worktree & Branch, Sync and Switch to `main`

Run the `finish` helper **from `MAIN_ROOT`** (important on Windows so no shell handle locks `WORKTREE_PATH`):

- **Windows (PowerShell)**:
  ```powershell
  Set-Location "<MAIN_ROOT>"
  pwsh -NoProfile -File "<skill-dir>/scripts/wt-flow.ps1" finish -Pr "<PR_NUMBER>" -WorktreePath "<WORKTREE_PATH>" -Branch "<BRANCH>" -BaseBranch "<BASE_BRANCH>"
  ```
- **macOS / Linux / Git Bash**:
  ```bash
  cd "<MAIN_ROOT>"
  bash "<skill-dir>/scripts/wt-flow.sh" finish "<PR_NUMBER>" "<WORKTREE_PATH>" "<BRANCH>" "<BASE_BRANCH>"
  ```

What `finish` does automatically:
1. Re-verifies `gh pr view <PR_NUMBER>` reports `state == MERGED`.
2. Verifies `WORKTREE_PATH` has no uncommitted edits (if only ignored/untracked build outputs remain after merge confirmation, re-run with `-Force` / `--force` after confirming no valuable files are untracked).
3. Removes `WORKTREE_PATH` via `git worktree remove` and runs `git worktree prune`.
4. Deletes local feature branch via `git branch -D <BRANCH>` (required after squash-merge since squash creates a new commit SHA on `main`).
5. Deletes remote branch `origin/<BRANCH>` if still present and runs `git fetch --prune origin`.
6. Keeps local `BASE_BRANCH` (`main`) up to date safely:
   - **If `MAIN_ROOT` is clean**: switches to `BASE_BRANCH` and fast-forwards to `origin/<BASE_BRANCH>`.
   - **If `MAIN_ROOT` has uncommitted changes on another branch**: fast-forwards local `BASE_BRANCH` ref via `git fetch origin <base>:<base>` **without** switching branches, preserving the user's in-progress work and clearly warning them.
   - **If `MAIN_ROOT` has uncommitted changes on `BASE_BRANCH`**: fetches `origin/<BASE_BRANCH>` without touching local edits and clearly warns the user.

### Step 5: Report Summary to the User

Provide a concise final report containing:
- **Changes & Verification**: brief summary of what was implemented and what tests/checks passed.
- **PR & Merge**: PR URL, merge strategy (`squash`), and merge commit SHA.
- **Git State**: confirmation that the worktree and feature branch (local + remote) were cleaned up, the current active branch in `MAIN_ROOT`, and the latest synced `main` commit SHA.

---

## Aborting an Unmerged Worktree

If the user decides to cancel the task before merging (or no changes were needed):

- **Windows (PowerShell)**:
  ```powershell
  Set-Location "<MAIN_ROOT>"
  pwsh -NoProfile -File "<skill-dir>/scripts/wt-flow.ps1" abort -WorktreePath "<WORKTREE_PATH>" -Branch "<BRANCH>"
  ```
- **macOS / Linux / Git Bash**:
  ```bash
  cd "<MAIN_ROOT>"
  bash "<skill-dir>/scripts/wt-flow.sh" abort "<WORKTREE_PATH>" "<BRANCH>"
  ```

Pass `-Force` / `--force` only when the user explicitly confirms discarding uncommitted edits or unmerged commits in that worktree.
