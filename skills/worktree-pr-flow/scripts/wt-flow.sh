#!/usr/bin/env bash
# Cross-platform Git worktree + GitHub PR lifecycle helper for the worktree-pr-flow skill (Bash).
#
# Usage:
#   wt-flow.sh preflight [base-branch]
#   wt-flow.sh start <branch-name> [base-branch]
#   wt-flow.sh finish <pr-number-or-url> <worktree-path> <branch-name> [base-branch] [--force]
#   wt-flow.sh abort <worktree-path> <branch-name> [--force]

set -euo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

warn() {
  echo "WARNING: $*" >&2
}

normalize_path() {
  local p="$1"
  if [[ -d "$p" ]]; then
    (cd "$p" && pwd -P)
  else
    local dir base
    dir="$(dirname "$p")"
    base="$(basename "$p")"
    if [[ -d "$dir" ]]; then
      echo "$(cd "$dir" && pwd -P)/$base"
    else
      echo "${p%/}"
    fi
  fi
}

get_primary_repo_root() {
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    fail "Current directory is not inside a Git repository."
  fi
  local first_wt
  first_wt="$(git worktree list --porcelain | awk '/^worktree / { print substr($0, 10); exit }')"
  if [[ -n "$first_wt" ]]; then
    normalize_path "$first_wt"
  else
    normalize_path "$(git rev-parse --show-toplevel)"
  fi
}

get_git_common_dir() {
  local main_root="$1"
  local raw
  raw="$(git -C "$main_root" rev-parse --git-common-dir)"
  if [[ "$raw" = /* || "$raw" =~ ^[A-Za-z]:[\\/] ]]; then
    normalize_path "$raw"
  else
    normalize_path "$main_root/$raw"
  fi
}

resolve_base_branch() {
  local main_root="$1"
  local requested="${2:-}"
  if [[ -n "$requested" ]]; then
    echo "$requested"
    return
  fi

  local sym
  if sym="$(git -C "$main_root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)"; then
    echo "${sym#origin/}"
    return
  fi

  if git -C "$main_root" show-ref --verify --quiet refs/remotes/origin/main; then
    echo "main"
    return
  fi

  if git -C "$main_root" show-ref --verify --quiet refs/remotes/origin/master; then
    echo "master"
    return
  fi

  if command -v gh >/dev/null 2>&1; then
    local gh_default
    if gh_default="$(cd "$main_root" && gh repo view --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)" && [[ -n "$gh_default" ]]; then
      echo "$gh_default"
      return
    fi
  fi

  echo "main"
}

ensure_worktrees_excluded() {
  local main_root="$1"
  if git -C "$main_root" check-ignore -q ".worktrees/" 2>/dev/null; then
    echo "false"
    return
  fi

  local common_dir info_dir exclude_file
  common_dir="$(get_git_common_dir "$main_root")"
  info_dir="$common_dir/info"
  exclude_file="$info_dir/exclude"
  mkdir -p "$info_dir"
  if [[ ! -f "$exclude_file" ]] || ! grep -Eq '^\.worktrees/?$' "$exclude_file"; then
    printf '\n.worktrees/\n' >> "$exclude_file"
    echo "true"
  else
    echo "false"
  fi
}

assert_preflight() {
  local main_root="$1"
  if ! git -C "$main_root" remote get-url origin >/dev/null 2>&1; then
    fail "Git remote 'origin' is not configured in $main_root."
  fi
  if ! command -v gh >/dev/null 2>&1; then
    fail "GitHub CLI ('gh') is not installed or not in PATH. Install it from https://cli.github.com/ and run 'gh auth login'."
  fi
  if ! gh auth status >/dev/null 2>&1; then
    fail "GitHub CLI is not authenticated. Run 'gh auth login' first."
  fi
}

get_dir_slug() {
  local branch="$1"
  local slug
  slug="$(printf '%s' "$branch" | sed -E 's/[^a-zA-Z0-9._-]+/-/g; s/-{2,}/-/g; s/^[.-]+//; s/[.-]+$//')"
  [[ -n "$slug" ]] || fail "Could not derive a valid directory name from branch '$branch'."
  echo "$slug"
}

find_worktree_for_branch() {
  local main_root="$1"
  local target_branch="$2"
  git -C "$main_root" worktree list --porcelain | awk -v target="refs/heads/$target_branch" '
    /^worktree / { wt = substr($0, 10) }
    /^branch /   { if (substr($0, 8) == target) { print wt; exit } }
  '
}

is_registered_worktree() {
  local main_root="$1"
  local target_path="$2"
  local wt
  while IFS= read -r wt; do
    if [[ "$(normalize_path "$wt")" == "$target_path" ]]; then
      return 0
    fi
  done < <(git -C "$main_root" worktree list --porcelain | awk '/^worktree / { print substr($0, 10) }')
  return 1
}

sync_local_base_safely() {
  local main_root="$1"
  local base="$2"
  local base_wt
  base_wt="$(find_worktree_for_branch "$main_root" "$base")"

  if [[ -n "$base_wt" ]]; then
    if [[ -z "$(git -C "$base_wt" status --porcelain)" ]]; then
      if ! git -C "$base_wt" merge --ff-only "origin/$base" >/dev/null 2>&1; then
        warn "Could not fast-forward '$base' in $base_wt; basing new worktree directly on origin/$base."
      fi
    else
      warn "Worktree $base_wt on '$base' has uncommitted changes; skipping fast-forward to protect local edits."
    fi
  else
    if ! git -C "$main_root" fetch origin "$base:$base" >/dev/null 2>&1; then
      warn "Could not fast-forward local ref '$base' to origin/$base; basing new worktree directly on origin/$base."
    fi
  fi
}

ACTION="${1:-}"
shift || true

case "$ACTION" in
  preflight)
    BASE_REQ="${1:-}"
    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    EXCLUDED_ADDED="$(ensure_worktrees_excluded "$MAIN_ROOT")"
    ORIGIN_URL="$(git -C "$MAIN_ROOT" remote get-url origin)"
    PRIMARY_BRANCH="$(git -C "$MAIN_ROOT" branch --show-current)"
    PRIMARY_DIRTY="false"
    [[ -n "$(git -C "$MAIN_ROOT" status --porcelain)" ]] && PRIMARY_DIRTY="true"

    echo "MAIN_ROOT=$MAIN_ROOT"
    echo "ORIGIN_URL=$ORIGIN_URL"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "PRIMARY_BRANCH=$PRIMARY_BRANCH"
    echo "PRIMARY_DIRTY=$PRIMARY_DIRTY"
    echo "WORKTREES_EXCLUDED_ADDED=$EXCLUDED_ADDED"
    ;;

  start)
    BRANCH="${1:-}"
    BASE_REQ="${2:-}"
    [[ -n "$BRANCH" ]] || fail "Usage: wt-flow.sh start <branch-name> [base-branch]"

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    ensure_worktrees_excluded "$MAIN_ROOT" >/dev/null

    git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || fail "Invalid Git branch name: '$BRANCH'"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Feature branch name must not equal the base branch ('$BASE_BRANCH')."

    git -C "$MAIN_ROOT" worktree prune
    if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
      fail "Local branch '$BRANCH' already exists. Choose a different branch name or delete the old branch first."
    fi

    DIR_SLUG="$(get_dir_slug "$BRANCH")"
    WORKTREES_ROOT="$MAIN_ROOT/.worktrees"
    TARGET_PATH="$WORKTREES_ROOT/$DIR_SLUG"
    [[ ! -e "$TARGET_PATH" ]] || fail "Target worktree directory already exists: $TARGET_PATH"

    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH"
    git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/remotes/origin/$BASE_BRANCH" \
      || fail "Remote branch 'origin/$BASE_BRANCH' does not exist."

    sync_local_base_safely "$MAIN_ROOT" "$BASE_BRANCH"

    mkdir -p "$WORKTREES_ROOT"
    git -C "$MAIN_ROOT" worktree add -b "$BRANCH" "$TARGET_PATH" "origin/$BASE_BRANCH"

    WT_HEAD="$(git -C "$TARGET_PATH" rev-parse --short HEAD)"
    WT_BRANCH="$(git -C "$TARGET_PATH" branch --show-current)"
    [[ "$WT_BRANCH" == "$BRANCH" ]] || fail "Worktree verification failed: expected branch '$BRANCH', got '$WT_BRANCH'."

    echo "MAIN_ROOT=$MAIN_ROOT"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BRANCH=$BRANCH"
    echo "WORKTREE_PATH=$(normalize_path "$TARGET_PATH")"
    echo "BASE_COMMIT=$WT_HEAD"
    ;;

  finish)
    FORCE="false"
    POSITIONAL=()
    for arg in "$@"; do
      if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then
        FORCE="true"
      else
        POSITIONAL+=("$arg")
      fi
    done

    PR_REF="${POSITIONAL[0]:-}"
    WT_PATH="${POSITIONAL[1]:-}"
    BRANCH="${POSITIONAL[2]:-}"
    BASE_REQ="${POSITIONAL[3]:-}"
    [[ -n "$PR_REF" && -n "$WT_PATH" && -n "$BRANCH" ]] \
      || fail "Usage: wt-flow.sh finish <pr-number-or-url> <worktree-path> <branch-name> [base-branch] [--force]"

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Refusing to delete base branch '$BASE_BRANCH'."

    NORM_WT="$(normalize_path "$WT_PATH")"
    [[ "$NORM_WT" != "$MAIN_ROOT" ]] || fail "Refusing to remove the primary repository root ($MAIN_ROOT)."

    cd "$MAIN_ROOT"

    PR_STATE="$(gh pr view "$PR_REF" --json state -q .state)"
    PR_URL="$(gh pr view "$PR_REF" --json url -q .url)"
    MERGE_COMMIT="$(gh pr view "$PR_REF" --json mergeCommit -q '.mergeCommit.oid // ""')"
    [[ "$PR_STATE" == "MERGED" ]] \
      || fail "PR '$PR_REF' is in state '$PR_STATE' (expected 'MERGED'). Refusing to clean up worktree and branch."

    WORKTREE_REMOVED="false"
    if is_registered_worktree "$MAIN_ROOT" "$NORM_WT"; then
      if [[ -d "$NORM_WT" && "$FORCE" != "true" ]]; then
        WT_DIRTY="$(git -C "$NORM_WT" status --porcelain)"
        if [[ -n "$WT_DIRTY" ]]; then
          fail "Worktree '$NORM_WT' has uncommitted/untracked files. Inspect them first, or re-run with --force if disposable:\n$WT_DIRTY"
        fi
      fi
      if [[ "$FORCE" == "true" ]]; then
        git -C "$MAIN_ROOT" worktree remove --force "$NORM_WT"
      else
        git -C "$MAIN_ROOT" worktree remove "$NORM_WT"
      fi
      WORKTREE_REMOVED="true"
    elif [[ -e "$NORM_WT" ]]; then
      fail "Path '$NORM_WT' exists on disk but is not a registered Git worktree. Refusing to delete arbitrary directory."
    fi

    git -C "$MAIN_ROOT" worktree prune

    LOCAL_BRANCH_DELETED="false"
    if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
      git -C "$MAIN_ROOT" branch -D "$BRANCH"
      LOCAL_BRANCH_DELETED="true"
    fi

    REMOTE_BRANCH_DELETED="false"
    if [[ -n "$(git -C "$MAIN_ROOT" ls-remote --heads origin "$BRANCH" 2>/dev/null)" ]]; then
      if git -C "$MAIN_ROOT" push origin --delete "$BRANCH" >/dev/null 2>&1; then
        REMOTE_BRANCH_DELETED="true"
      fi
    fi

    git -C "$MAIN_ROOT" fetch --prune origin
    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH"

    CURRENT_BRANCH="$(git -C "$MAIN_ROOT" branch --show-current)"
    MAIN_DIRTY="$(git -C "$MAIN_ROOT" status --porcelain)"
    SWITCHED_TO_BASE="false"
    BASE_SYNCED="false"

    if [[ -z "$MAIN_DIRTY" ]]; then
      if [[ "$CURRENT_BRANCH" != "$BASE_BRANCH" ]]; then
        if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BASE_BRANCH"; then
          git -C "$MAIN_ROOT" switch "$BASE_BRANCH"
        else
          git -C "$MAIN_ROOT" switch -c "$BASE_BRANCH" --track "origin/$BASE_BRANCH"
        fi
      fi
      SWITCHED_TO_BASE="true"
      if git -C "$MAIN_ROOT" merge --ff-only "origin/$BASE_BRANCH"; then
        BASE_SYNCED="true"
      else
        warn "Switched to '$BASE_BRANCH' but could not fast-forward to origin/$BASE_BRANCH."
      fi
    else
      if [[ "$CURRENT_BRANCH" != "$BASE_BRANCH" ]]; then
        if git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH:$BASE_BRANCH" >/dev/null 2>&1; then
          BASE_SYNCED="true"
        fi
        warn "Primary repo has uncommitted changes on '$CURRENT_BRANCH'. Updated local '$BASE_BRANCH' ref without switching branches to protect your in-progress work."
      else
        warn "Primary repo is on '$BASE_BRANCH' with uncommitted changes. Fetched origin/$BASE_BRANCH without merging to protect your local edits."
      fi
    fi

    ACTIVE_BRANCH="$(git -C "$MAIN_ROOT" branch --show-current)"
    BASE_COMMIT="$(git -C "$MAIN_ROOT" rev-parse --short "refs/heads/$BASE_BRANCH" 2>/dev/null || true)"

    echo "PR_STATE=MERGED"
    echo "PR_URL=$PR_URL"
    echo "MERGE_COMMIT=$MERGE_COMMIT"
    echo "WORKTREE_REMOVED=$WORKTREE_REMOVED"
    echo "LOCAL_BRANCH_DELETED=$LOCAL_BRANCH_DELETED"
    echo "REMOTE_BRANCH_DELETED=$REMOTE_BRANCH_DELETED"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BASE_COMMIT=$BASE_COMMIT"
    echo "BASE_SYNCED=$BASE_SYNCED"
    echo "ACTIVE_BRANCH=$ACTIVE_BRANCH"
    echo "SWITCHED_TO_BASE=$SWITCHED_TO_BASE"
    ;;

  abort)
    FORCE="false"
    POSITIONAL=()
    for arg in "$@"; do
      if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then
        FORCE="true"
      else
        POSITIONAL+=("$arg")
      fi
    done

    WT_PATH="${POSITIONAL[0]:-}"
    BRANCH="${POSITIONAL[1]:-}"
    BASE_REQ="${POSITIONAL[2]:-}"
    [[ -n "$WT_PATH" && -n "$BRANCH" ]] || fail "Usage: wt-flow.sh abort <worktree-path> <branch-name> [base-branch] [--force]"

    MAIN_ROOT="$(get_primary_repo_root)"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Refusing to abort/delete base branch '$BASE_BRANCH'."

    NORM_WT="$(normalize_path "$WT_PATH")"
    [[ "$NORM_WT" != "$MAIN_ROOT" ]] || fail "Refusing to remove the primary repository root ($MAIN_ROOT)."

    cd "$MAIN_ROOT"

    if is_registered_worktree "$MAIN_ROOT" "$NORM_WT"; then
      if [[ -d "$NORM_WT" && "$FORCE" != "true" ]]; then
        WT_DIRTY="$(git -C "$NORM_WT" status --porcelain)"
        [[ -z "$WT_DIRTY" ]] || fail "Worktree '$NORM_WT' has uncommitted changes. Re-run with --force to discard them."
        AHEAD="$(git -C "$NORM_WT" rev-list --count "origin/${BASE_BRANCH}..HEAD" 2>/dev/null || echo 0)"
        [[ "$AHEAD" -eq 0 ]] || fail "Branch '$BRANCH' has $AHEAD unmerged commit(s) ahead of origin/$BASE_BRANCH. Re-run with --force to discard them."
      fi
      if [[ "$FORCE" == "true" ]]; then
        git -C "$MAIN_ROOT" worktree remove --force "$NORM_WT"
      else
        git -C "$MAIN_ROOT" worktree remove "$NORM_WT"
      fi
    elif [[ -e "$NORM_WT" ]]; then
      fail "Path '$NORM_WT' exists on disk but is not a registered Git worktree."
    fi

    git -C "$MAIN_ROOT" worktree prune

    if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
      if [[ "$FORCE" == "true" ]]; then
        git -C "$MAIN_ROOT" branch -D "$BRANCH"
      else
        git -C "$MAIN_ROOT" branch -d "$BRANCH"
      fi
    fi

    echo "ABORTED=true"
    echo "WORKTREE_REMOVED=$NORM_WT"
    echo "BRANCH_DELETED=$BRANCH"
    ;;

  *)
    fail "Unknown action '$ACTION'. Expected one of: preflight, start, finish, abort"
    ;;
esac
