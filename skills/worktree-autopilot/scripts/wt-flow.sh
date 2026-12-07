#!/usr/bin/env bash
# Git worktree + GitHub PR lifecycle helper for worktree-autopilot (Bash).
# Usage:
#   wt-flow.sh preflight [base-branch]
#   wt-flow.sh start <branch> [base-branch]
#   wt-flow.sh sync <worktree-path> [base-branch]
#   wt-flow.sh finish <pr> <worktree-path> <branch> [base-branch] [--force]
#   wt-flow.sh abort <worktree-path> <branch> [base-branch] [--force]

set -euo pipefail

fail() { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

normalize_path() {
  local p="$1"
  if [[ -d "$p" ]]; then
    (cd "$p" && pwd -P)
  else
    local dir base
    dir="$(dirname "$p")"; base="$(basename "$p")"
    if [[ -d "$dir" ]]; then echo "$(cd "$dir" && pwd -P)/$base"; else echo "${p%/}"; fi
  fi
}

get_primary_repo_root() {
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "Current directory is not inside a Git repository."
  local first_wt
  first_wt="$(git worktree list --porcelain | awk '/^worktree / { print substr($0, 10); exit }')"
  normalize_path "${first_wt:-$(git rev-parse --show-toplevel)}"
}

get_git_common_dir() {
  local main_root="$1" raw
  raw="$(git -C "$main_root" rev-parse --git-common-dir)"
  if [[ "$raw" = /* || "$raw" =~ ^[A-Za-z]:[\\/] ]]; then normalize_path "$raw"; else normalize_path "$main_root/$raw"; fi
}

resolve_base_branch() {
  local main_root="$1" requested="${2:-}" sym gh_default
  [[ -n "$requested" ]] && { echo "$requested"; return; }
  if sym="$(git -C "$main_root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)"; then
    echo "${sym#origin/}"; return
  fi
  for cand in main master; do
    if git -C "$main_root" show-ref --verify --quiet "refs/remotes/origin/$cand"; then echo "$cand"; return; fi
  done
  if command -v gh >/dev/null 2>&1 && gh_default="$(cd "$main_root" && gh repo view --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)" && [[ -n "$gh_default" ]]; then
    echo "$gh_default"; return
  fi
  echo "main"
}

ensure_worktrees_excluded() {
  local main_root="$1" info_dir exclude_file
  git -C "$main_root" check-ignore -q ".worktrees/" 2>/dev/null && { echo "false"; return; }
  info_dir="$(get_git_common_dir "$main_root")/info"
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
  git -C "$main_root" remote get-url origin >/dev/null 2>&1 || fail "Git remote 'origin' is not configured in $main_root."
  command -v gh >/dev/null 2>&1 || fail "GitHub CLI ('gh') is not installed or not in PATH."
  gh auth status >/dev/null 2>&1 || fail "GitHub CLI is not authenticated. Run 'gh auth login' first."
}

get_dir_slug() {
  local slug
  slug="$(printf '%s' "$1" | sed -E 's/[^a-zA-Z0-9._-]+/-/g; s/-{2,}/-/g; s/^[.-]+//; s/[.-]+$//')"
  [[ -n "$slug" ]] || fail "Could not derive directory slug from '$1'."
  echo "$slug"
}

find_worktree_for_branch() {
  git -C "$1" worktree list --porcelain | awk -v target="refs/heads/$2" '
    /^worktree / { wt = substr($0, 10) }
    /^branch /   { if (substr($0, 8) == target) { print wt; exit } }
  '
}

is_registered_worktree() {
  local main_root="$1" target_path="$2" wt
  while IFS= read -r wt; do
    [[ "$(normalize_path "$wt")" == "$target_path" ]] && return 0
  done < <(git -C "$main_root" worktree list --porcelain | awk '/^worktree / { print substr($0, 10) }')
  return 1
}

git_path_exists() {
  local repo="$1" rel="$2" p
  p="$(git -C "$repo" rev-parse --git-path "$rel")"
  [[ "$p" = /* || "$p" =~ ^[A-Za-z]:[\\/] ]] || p="$repo/$p"
  [[ -e "$p" ]]
}

sync_local_base_safely() {
  local main_root="$1" base="$2" base_wt
  base_wt="$(find_worktree_for_branch "$main_root" "$base")"
  if [[ -n "$base_wt" ]]; then
    if [[ -z "$(git -C "$base_wt" status --porcelain)" ]]; then
      git -C "$base_wt" merge --ff-only "origin/$base" >/dev/null 2>&1 \
        || warn "Could not fast-forward '$base' in $base_wt; continuing from origin/$base."
    else
      warn "Worktree $base_wt on '$base' has uncommitted changes; skipping fast-forward."
    fi
  else
    git -C "$main_root" fetch origin "$base:$base" >/dev/null 2>&1 \
      || warn "Could not fast-forward local ref '$base'; continuing from origin/$base."
  fi
}

remove_registered_worktree() {
  local main_root="$1" norm_wt="$2" force="$3" check_unmerged="$4" base="$5"
  if ! is_registered_worktree "$main_root" "$norm_wt"; then
    [[ ! -e "$norm_wt" ]] || fail "Path '$norm_wt' exists on disk but is not a registered Git worktree. Refusing to delete."
    echo "false"; return
  fi
  if [[ -d "$norm_wt" && "$force" != "true" ]]; then
    local wt_dirty ahead
    wt_dirty="$(git -C "$norm_wt" status --porcelain)"
    [[ -z "$wt_dirty" ]] || fail "Worktree '$norm_wt' has uncommitted/untracked files. Inspect them or re-run with --force:\n$wt_dirty"
    if [[ "$check_unmerged" == "true" ]]; then
      ahead="$(git -C "$norm_wt" rev-list --count "origin/${base}..HEAD" 2>/dev/null || echo 0)"
      [[ "$ahead" -eq 0 ]] || fail "Branch has $ahead unmerged commit(s) ahead of origin/$base. Re-run with --force to discard."
    fi
  fi
  if [[ "$force" == "true" ]]; then
    git -C "$main_root" worktree remove --force "$norm_wt"
  else
    git -C "$main_root" worktree remove "$norm_wt"
  fi
  echo "true"
}

ACTION="${1:-}"
shift || true

case "$ACTION" in
  preflight)
    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "${1:-}")"
    EXCLUDED_ADDED="$(ensure_worktrees_excluded "$MAIN_ROOT")"
    PRIMARY_DIRTY="false"
    [[ -n "$(git -C "$MAIN_ROOT" status --porcelain)" ]] && PRIMARY_DIRTY="true"
    echo "MAIN_ROOT=$MAIN_ROOT"
    echo "ORIGIN_URL=$(git -C "$MAIN_ROOT" remote get-url origin)"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "PRIMARY_BRANCH=$(git -C "$MAIN_ROOT" branch --show-current)"
    echo "PRIMARY_DIRTY=$PRIMARY_DIRTY"
    echo "WORKTREES_EXCLUDED_ADDED=$EXCLUDED_ADDED"
    ;;

  start)
    BRANCH="${1:-}"; BASE_REQ="${2:-}"
    [[ -n "$BRANCH" ]] || fail "Usage: wt-flow.sh start <branch> [base-branch]"
    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    ensure_worktrees_excluded "$MAIN_ROOT" >/dev/null

    git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || fail "Invalid Git branch name: '$BRANCH'"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Feature branch must not equal base branch ('$BASE_BRANCH')."

    git -C "$MAIN_ROOT" worktree prune
    git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH" \
      && fail "Local branch '$BRANCH' already exists. Choose a unique suffix or delete it first."

    WORKTREES_ROOT="$MAIN_ROOT/.worktrees"
    TARGET_PATH="$WORKTREES_ROOT/$(get_dir_slug "$BRANCH")"
    [[ ! -e "$TARGET_PATH" ]] || fail "Target worktree directory already exists: $TARGET_PATH"

    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH"
    git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/remotes/origin/$BASE_BRANCH" \
      || fail "Remote branch 'origin/$BASE_BRANCH' does not exist."

    sync_local_base_safely "$MAIN_ROOT" "$BASE_BRANCH"
    mkdir -p "$WORKTREES_ROOT"
    git -C "$MAIN_ROOT" worktree add -b "$BRANCH" "$TARGET_PATH" "origin/$BASE_BRANCH"

    WT_BRANCH="$(git -C "$TARGET_PATH" branch --show-current)"
    [[ "$WT_BRANCH" == "$BRANCH" ]] || fail "Worktree verification failed: expected '$BRANCH', got '$WT_BRANCH'."

    echo "MAIN_ROOT=$MAIN_ROOT"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BRANCH=$BRANCH"
    echo "WORKTREE_PATH=$(normalize_path "$TARGET_PATH")"
    echo "BASE_COMMIT=$(git -C "$TARGET_PATH" rev-parse --short HEAD)"
    ;;

  sync)
    WT_PATH="${1:-}"; BASE_REQ="${2:-}"
    [[ -n "$WT_PATH" ]] || fail "Usage: wt-flow.sh sync <worktree-path> [base-branch]"
    MAIN_ROOT="$(get_primary_repo_root)"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    NORM_WT="$(normalize_path "$WT_PATH")"
    [[ "$NORM_WT" != "$MAIN_ROOT" ]] || fail "Refusing to rebase primary repo root ($MAIN_ROOT)."
    is_registered_worktree "$MAIN_ROOT" "$NORM_WT" || fail "Path '$NORM_WT' is not a registered Git worktree."

    if git_path_exists "$NORM_WT" "rebase-merge" || git_path_exists "$NORM_WT" "rebase-apply"; then
      fail "Worktree '$NORM_WT' already has a rebase in progress. Resolve and run 'git rebase --continue' or 'git rebase --abort'."
    fi
    WT_DIRTY="$(git -C "$NORM_WT" status --porcelain)"
    [[ -z "$WT_DIRTY" ]] || fail "Worktree '$NORM_WT' has uncommitted changes. Commit or clean them before syncing."

    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH"
    BEHIND="$(git -C "$NORM_WT" rev-list --count "HEAD..origin/$BASE_BRANCH")"
    if [[ "$BEHIND" -eq 0 ]]; then
      echo "SYNC_STATUS=UP_TO_DATE"
      echo "BASE_BRANCH=$BASE_BRANCH"
      echo "HEAD_COMMIT=$(git -C "$NORM_WT" rev-parse --short HEAD)"
      echo "CONFLICT_FILES="
      exit 0
    fi

    if git -C "$NORM_WT" -c merge.conflictStyle=diff3 rebase "origin/$BASE_BRANCH" >/dev/null 2>&1; then
      echo "SYNC_STATUS=REBASED"
      echo "BASE_BRANCH=$BASE_BRANCH"
      echo "HEAD_COMMIT=$(git -C "$NORM_WT" rev-parse --short HEAD)"
      echo "CONFLICT_FILES="
      exit 0
    fi

    if git_path_exists "$NORM_WT" "rebase-merge" || git_path_exists "$NORM_WT" "rebase-apply"; then
      CONFLICTS="$(git -C "$NORM_WT" diff --name-only --diff-filter=U || true)"
      COUNT="$(printf '%s\n' "$CONFLICTS" | awk 'NF { c++ } END { print c+0 }')"
      LIST="$(printf '%s\n' "$CONFLICTS" | awk 'NF { if (n++) printf ";"; printf "%s", $0 }')"
      echo "SYNC_STATUS=CONFLICT"
      echo "BASE_BRANCH=$BASE_BRANCH"
      echo "CONFLICT_COUNT=$COUNT"
      echo "CONFLICT_FILES=$LIST"
      exit 2
    fi

    fail "git rebase origin/$BASE_BRANCH failed unexpectedly."
    ;;

  finish)
    FORCE="false"; POSITIONAL=()
    for arg in "$@"; do
      if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then FORCE="true"; else POSITIONAL+=("$arg"); fi
    done
    PR_REF="${POSITIONAL[0]:-}"; WT_PATH="${POSITIONAL[1]:-}"; BRANCH="${POSITIONAL[2]:-}"; BASE_REQ="${POSITIONAL[3]:-}"
    [[ -n "$PR_REF" && -n "$WT_PATH" && -n "$BRANCH" ]] \
      || fail "Usage: wt-flow.sh finish <pr> <worktree-path> <branch> [base-branch] [--force]"

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Refusing to delete base branch '$BASE_BRANCH'."
    NORM_WT="$(normalize_path "$WT_PATH")"
    [[ "$NORM_WT" != "$MAIN_ROOT" ]] || fail "Refusing to remove primary repo root ($MAIN_ROOT)."

    cd "$MAIN_ROOT"
    PR_STATE="$(gh pr view "$PR_REF" --json state -q .state)"
    PR_URL="$(gh pr view "$PR_REF" --json url -q .url)"
    MERGE_COMMIT="$(gh pr view "$PR_REF" --json mergeCommit -q '.mergeCommit.oid // ""')"
    [[ "$PR_STATE" == "MERGED" ]] || fail "PR '$PR_REF' is '$PR_STATE' (expected 'MERGED'). Refusing cleanup."

    WORKTREE_REMOVED="$(remove_registered_worktree "$MAIN_ROOT" "$NORM_WT" "$FORCE" "false" "$BASE_BRANCH")"
    git -C "$MAIN_ROOT" worktree prune

    LOCAL_DELETED="false"
    if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
      git -C "$MAIN_ROOT" branch -D "$BRANCH"
      LOCAL_DELETED="true"
    fi

    REMOTE_DELETED="false"
    if [[ -n "$(git -C "$MAIN_ROOT" ls-remote --heads origin "$BRANCH" 2>/dev/null)" ]]; then
      git -C "$MAIN_ROOT" push origin --delete "$BRANCH" >/dev/null 2>&1 && REMOTE_DELETED="true"
    fi

    git -C "$MAIN_ROOT" fetch --prune origin
    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH"

    CURRENT_BRANCH="$(git -C "$MAIN_ROOT" branch --show-current)"
    MAIN_DIRTY="$(git -C "$MAIN_ROOT" status --porcelain)"
    SWITCHED_TO_BASE="false"; BASE_SYNCED="false"

    if [[ -z "$MAIN_DIRTY" ]]; then
      if [[ "$CURRENT_BRANCH" != "$BASE_BRANCH" ]]; then
        if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BASE_BRANCH"; then
          git -C "$MAIN_ROOT" switch "$BASE_BRANCH"
        else
          git -C "$MAIN_ROOT" switch -c "$BASE_BRANCH" --track "origin/$BASE_BRANCH"
        fi
      fi
      SWITCHED_TO_BASE="true"
      if git -C "$MAIN_ROOT" merge --ff-only "origin/$BASE_BRANCH"; then BASE_SYNCED="true"; else
        warn "Switched to '$BASE_BRANCH' but could not fast-forward to origin/$BASE_BRANCH."
      fi
    elif [[ "$CURRENT_BRANCH" != "$BASE_BRANCH" ]]; then
      git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH:$BASE_BRANCH" >/dev/null 2>&1 && BASE_SYNCED="true"
      warn "Primary repo has uncommitted changes on '$CURRENT_BRANCH'. Updated local '$BASE_BRANCH' ref without switching."
    else
      warn "Primary repo is on '$BASE_BRANCH' with uncommitted changes. Fetched origin/$BASE_BRANCH without merging."
    fi

    echo "PR_STATE=MERGED"
    echo "PR_URL=$PR_URL"
    echo "MERGE_COMMIT=$MERGE_COMMIT"
    echo "WORKTREE_REMOVED=$WORKTREE_REMOVED"
    echo "LOCAL_BRANCH_DELETED=$LOCAL_DELETED"
    echo "REMOTE_BRANCH_DELETED=$REMOTE_DELETED"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BASE_COMMIT=$(git -C "$MAIN_ROOT" rev-parse --short "refs/heads/$BASE_BRANCH" 2>/dev/null || true)"
    echo "BASE_SYNCED=$BASE_SYNCED"
    echo "ACTIVE_BRANCH=$(git -C "$MAIN_ROOT" branch --show-current)"
    echo "SWITCHED_TO_BASE=$SWITCHED_TO_BASE"
    ;;

  abort)
    FORCE="false"; POSITIONAL=()
    for arg in "$@"; do
      if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then FORCE="true"; else POSITIONAL+=("$arg"); fi
    done
    WT_PATH="${POSITIONAL[0]:-}"; BRANCH="${POSITIONAL[1]:-}"; BASE_REQ="${POSITIONAL[2]:-}"
    [[ -n "$WT_PATH" && -n "$BRANCH" ]] || fail "Usage: wt-flow.sh abort <worktree-path> <branch> [base-branch] [--force]"

    MAIN_ROOT="$(get_primary_repo_root)"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Refusing to abort/delete base branch '$BASE_BRANCH'."
    NORM_WT="$(normalize_path "$WT_PATH")"
    [[ "$NORM_WT" != "$MAIN_ROOT" ]] || fail "Refusing to remove primary repo root ($MAIN_ROOT)."

    cd "$MAIN_ROOT"
    remove_registered_worktree "$MAIN_ROOT" "$NORM_WT" "$FORCE" "true" "$BASE_BRANCH" >/dev/null
    git -C "$MAIN_ROOT" worktree prune

    if git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
      if [[ "$FORCE" == "true" ]]; then git -C "$MAIN_ROOT" branch -D "$BRANCH"; else git -C "$MAIN_ROOT" branch -d "$BRANCH"; fi
    fi

    echo "ABORTED=true"
    echo "WORKTREE_REMOVED=$NORM_WT"
    echo "BRANCH_DELETED=$BRANCH"
    ;;

  *)
    fail "Unknown action '$ACTION'. Expected: preflight, start, sync, finish, abort"
    ;;
esac
