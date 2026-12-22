#!/usr/bin/env bash
# Git worktree + GitHub PR lifecycle helper for worktree-autopilot (Bash).
# Usage:
#   wt-flow.sh preflight [base-branch]
#   wt-flow.sh start <branch> [base-branch] [--copy-env] [--init-submodules]
#   wt-flow.sh sync <worktree-path> [base-branch]
#   wt-flow.sh continue <worktree-path> [base-branch]
#   wt-flow.sh wait-ci <pr> [--timeout <sec>] [--poll <sec>] [--grace <sec>]
#   wt-flow.sh finish <pr> <worktree-path> <branch> [base-branch] [--switch-to-base] [--force]
#   wt-flow.sh abort <worktree-path> <branch> [base-branch] [--include-remote] [--force]
#   wt-flow.sh cleanup [base-branch] [--switch-to-base] [--force]

set -euo pipefail

# Prevent non-TTY hangs from interactive credential, SSH, editor, pager, or CLI prompts
# Note: Agent sandboxes often set GIT_EDITOR=false, which overrides '-c core.editor=true' and breaks 'git rebase --continue'!
export GIT_TERMINAL_PROMPT=0
export GH_PROMPT_DISABLED=1
export GIT_EDITOR=true
export GIT_SEQUENCE_EDITOR=true
export GIT_PAGER=cat
export GH_PAGER=cat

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

paths_equal() {
  local a="$1" b="$2"
  if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* || "${OS:-}" == "Windows_NT" ]]; then
    [[ "${a,,}" == "${b,,}" ]]
  else
    [[ "$a" == "$b" ]]
  fi
}

path_starts_with() {
  local path="$1" prefix="$2"
  if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* || "${OS:-}" == "Windows_NT" ]]; then
    [[ "${path,,}" == "${prefix,,}"/* || "${path,,}" == "${prefix,,}" ]]
  else
    [[ "$path" == "$prefix"/* || "$path" == "$prefix" ]]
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

load_repo_meta() {
  local main_root="$1" meta_out=""
  META_DEFAULT_BRANCH=""
  META_SQUASH="true"
  META_REBASE="true"
  META_MERGE="true"
  META_RECOMMENDED="squash"

  if command -v gh >/dev/null 2>&1; then
    meta_out="$(cd "$main_root" && gh repo view --json defaultBranchRef,squashMergeAllowed,rebaseMergeAllowed,mergeCommitAllowed \
      -q '[.defaultBranchRef.name // "", (.squashMergeAllowed|tostring), (.rebaseMergeAllowed|tostring), (.mergeCommitAllowed|tostring)] | @tsv' 2>/dev/null || true)"
    if [[ -n "$meta_out" ]]; then
      IFS=$'\t' read -r META_DEFAULT_BRANCH META_SQUASH META_REBASE META_MERGE <<< "$meta_out"
      if [[ "$META_SQUASH" == "true" ]]; then
        META_RECOMMENDED="squash"
      elif [[ "$META_REBASE" == "true" ]]; then
        META_RECOMMENDED="rebase"
      elif [[ "$META_MERGE" == "true" ]]; then
        META_RECOMMENDED="merge"
      fi
    fi
  fi
}

resolve_base_branch() {
  local main_root="$1" requested="${2:-}" default_hint="${3:-}" sym gh_default
  [[ -n "$requested" ]] && { echo "$requested"; return; }
  if sym="$(git -C "$main_root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)"; then
    echo "${sym#origin/}"; return
  fi
  for cand in main master; do
    if git -C "$main_root" show-ref --verify --quiet "refs/remotes/origin/$cand"; then echo "$cand"; return; fi
  done
  if [[ -n "$default_hint" ]]; then
    echo "$default_hint"; return
  fi
  if command -v gh >/dev/null 2>&1 && gh_default="$(cd "$main_root" && gh repo view --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)" && [[ -n "$gh_default" ]]; then
    echo "$gh_default"; return
  fi
  echo "main"
}

find_pr_template() {
  local root="$1" rel
  for rel in \
    ".github/pull_request_template.md" \
    ".github/PULL_REQUEST_TEMPLATE.md" \
    "docs/pull_request_template.md" \
    "pull_request_template.md" \
    "PULL_REQUEST_TEMPLATE.md"; do
    if [[ -f "$root/$rel" ]]; then
      echo "$rel"
      return
    fi
  done
  if [[ -d "$root/.github/PULL_REQUEST_TEMPLATE" ]]; then
    local first=""
    for f in "$root/.github/PULL_REQUEST_TEMPLATE"/*.md; do
      if [[ -f "$f" ]]; then
        first=".github/PULL_REQUEST_TEMPLATE/$(basename "$f")"
        break
      fi
    done
    if [[ -n "$first" ]]; then
      echo "$first"
      return
    fi
  fi
  echo ""
}

get_untracked_env_files() {
  local main_root="$1" list="" f name
  shopt -s nullglob dotglob
  for f in "$main_root"/.env "$main_root"/.env.*; do
    [[ -f "$f" ]] || continue
    name="$(basename "$f")"
    [[ "$name" =~ \.(example|sample|template|dist)$ ]] && continue
    if ! git -C "$main_root" ls-files --error-unmatch "$name" >/dev/null 2>&1; then
      list="${list:+$list;}$name"
    fi
  done
  shopt -u nullglob dotglob
  echo "$list"
}

has_workflows() {
  local root="$1" f
  if [[ -d "$root/.github/workflows" ]]; then
    for f in "$root/.github/workflows"/*.yml "$root/.github/workflows"/*.yaml; do
      if [[ -f "$f" ]]; then
        echo "true"
        return
      fi
    done
  fi
  echo "false"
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
    paths_equal "$(normalize_path "$wt")" "$target_path" && return 0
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

stop_worktree_locks() {
  local norm_wt="$1"
  if [[ -d "$norm_wt" ]]; then
    git -C "$norm_wt" fsmonitor--daemon stop >/dev/null 2>&1 || true
  fi
}

worktree_head() {
  local root="$1" path="$2" branch="$3" registered
  registered="$(find_worktree_for_branch "$root" "$branch")"
  [[ -n "$registered" && -d "$path" ]] && paths_equal "$(normalize_path "$registered")" "$path" \
    || fail "No registered worktree at '$path' on branch '$branch'. Refusing cleanup."
  git -C "$path" rev-parse --verify HEAD
}

remove_matching_remote() {
  local root="$1" ref="refs/heads/$2" expected="$3" remote
  remote="$(git -C "$root" ls-remote --heads origin "$ref")" || return 1
  [[ -n "$remote" ]] || return 1
  if [[ "$remote" != "$expected"$'\t'"$ref" ]]; then
    warn "Remote '$ref' has moved. Keeping it."
    return 1
  fi
  git -C "$root" push "--force-with-lease=$ref:$expected" origin ":$ref" >/dev/null 2>&1 \
    || { warn "Could not remove remote '$ref'. Check its current head."; return 1; }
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

  stop_worktree_locks "$norm_wt"

  local rm_args=(-C "$main_root" worktree remove)
  [[ "$force" == "true" ]] && rm_args+=(--force)
  rm_args+=("$norm_wt")

  if ! git "${rm_args[@]}" >/dev/null 2>&1; then
    sleep 1
    stop_worktree_locks "$norm_wt"
    git "${rm_args[@]}"
  fi
  echo "true"
}

sync_primary_after_merge() {
  local main_root="$1" base="$2" allow_switch="$3"
  git -C "$main_root" fetch --prune origin >/dev/null 2>&1
  git -C "$main_root" fetch origin "$base" >/dev/null 2>&1

  local current_branch main_dirty
  current_branch="$(git -C "$main_root" branch --show-current)"
  main_dirty="$(git -C "$main_root" status --porcelain)"
  SYNC_SWITCHED_TO_BASE="false"
  SYNC_BASE_SYNCED="false"

  if [[ "$current_branch" == "$base" ]]; then
    if [[ -z "$main_dirty" ]]; then
      if git -C "$main_root" merge --ff-only "origin/$base" >/dev/null 2>&1; then
        SYNC_BASE_SYNCED="true"
      else
        warn "Primary repo is on '$base' but could not fast-forward to origin/$base."
      fi
    else
      warn "Primary repo is on '$base' with uncommitted changes. Fetched origin/$base without merging."
    fi
  elif [[ "$allow_switch" == "true" && -z "$main_dirty" ]]; then
    if git -C "$main_root" show-ref --verify --quiet "refs/heads/$base"; then
      git -C "$main_root" switch "$base" >/dev/null 2>&1
    else
      git -C "$main_root" switch -c "$base" --track "origin/$base" >/dev/null 2>&1
    fi
    SYNC_SWITCHED_TO_BASE="true"
    if git -C "$main_root" merge --ff-only "origin/$base" >/dev/null 2>&1; then
      SYNC_BASE_SYNCED="true"
    else
      warn "Switched to '$base' but could not fast-forward to origin/$base."
    fi
  else
    # Preserve the user's checked-out branch in MAIN_ROOT and fast-forward local base ref in background
    if git -C "$main_root" fetch origin "$base:$base" >/dev/null 2>&1; then
      SYNC_BASE_SYNCED="true"
    else
      warn "Could not fast-forward local '$base' ref while preserving active branch '$current_branch'."
    fi
  fi

  SYNC_ACTIVE_BRANCH="$(git -C "$main_root" branch --show-current)"
  SYNC_BASE_COMMIT="$(git -C "$main_root" rev-parse --short "refs/heads/$base" 2>/dev/null || git -C "$main_root" rev-parse --short "refs/remotes/origin/$base" 2>/dev/null || true)"
}

ACTION="${1:-}"
shift || true

case "$ACTION" in
  preflight)
    BASE_REQ=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -BaseBranch|--base-branch|--base) BASE_REQ="${2:-}"; shift 2 ;;
        *) BASE_REQ="$1"; shift ;;
      esac
    done
    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    load_repo_meta "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ" "$META_DEFAULT_BRANCH")"
    EXCLUDED_ADDED="$(ensure_worktrees_excluded "$MAIN_ROOT")"
    PRIMARY_DIRTY="false"
    [[ -n "$(git -C "$MAIN_ROOT" status --porcelain)" ]] && PRIMARY_DIRTY="true"
    HAS_SUB="false"
    [[ -f "$MAIN_ROOT/.gitmodules" ]] && HAS_SUB="true"

    echo "MAIN_ROOT=$MAIN_ROOT"
    echo "ORIGIN_URL=$(git -C "$MAIN_ROOT" remote get-url origin)"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "PRIMARY_BRANCH=$(git -C "$MAIN_ROOT" branch --show-current)"
    echo "PRIMARY_DIRTY=$PRIMARY_DIRTY"
    echo "WORKTREES_EXCLUDED_ADDED=$EXCLUDED_ADDED"
    echo "RECOMMENDED_MERGE=$META_RECOMMENDED"
    echo "SQUASH_MERGE_ALLOWED=$META_SQUASH"
    echo "REBASE_MERGE_ALLOWED=$META_REBASE"
    echo "MERGE_COMMIT_ALLOWED=$META_MERGE"
    echo "HAS_WORKFLOWS=$(has_workflows "$MAIN_ROOT")"
    echo "PR_TEMPLATE=$(find_pr_template "$MAIN_ROOT")"
    echo "HAS_SUBMODULES=$HAS_SUB"
    echo "ENV_FILES_IN_MAIN=$(get_untracked_env_files "$MAIN_ROOT")"
    ;;

  start)
    COPY_ENV="false"; INIT_SUBMODULES="false"; BRANCH_ARG=""; BASE_ARG=""; POSITIONAL=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --copy-env|-CopyEnv) COPY_ENV="true"; shift ;;
        --init-submodules|-InitSubmodules) INIT_SUBMODULES="true"; shift ;;
        --branch|-Branch) BRANCH_ARG="${2:-}"; shift 2 ;;
        --base-branch|--base|-BaseBranch) BASE_ARG="${2:-}"; shift 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
      esac
    done
    BRANCH="${BRANCH_ARG:-${POSITIONAL[0]:-}}"
    BASE_REQ="${BASE_ARG:-${POSITIONAL[1]:-}}"
    [[ -n "$BRANCH" ]] || fail "Usage: wt-flow.sh start <branch> [base-branch] [--copy-env] [--init-submodules]"

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    load_repo_meta "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ" "$META_DEFAULT_BRANCH")"
    ensure_worktrees_excluded "$MAIN_ROOT" >/dev/null

    git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || fail "Invalid Git branch name: '$BRANCH'"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Feature branch must not equal base branch ('$BASE_BRANCH')."

    git -C "$MAIN_ROOT" worktree prune
    git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH" \
      && fail "Local branch '$BRANCH' already exists. Choose a unique suffix or delete it first."

    WORKTREES_ROOT="$MAIN_ROOT/.worktrees"
    TARGET_PATH="$WORKTREES_ROOT/$(get_dir_slug "$BRANCH")"
    [[ ! -e "$TARGET_PATH" ]] || fail "Target worktree directory already exists: $TARGET_PATH"

    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH" >/dev/null 2>&1
    git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/remotes/origin/$BASE_BRANCH" \
      || fail "Remote branch 'origin/$BASE_BRANCH' does not exist."

    sync_local_base_safely "$MAIN_ROOT" "$BASE_BRANCH"
    mkdir -p "$WORKTREES_ROOT"
    git -C "$MAIN_ROOT" -c core.longpaths=true worktree add -b "$BRANCH" "$TARGET_PATH" "origin/$BASE_BRANCH" >/dev/null 2>&1

    WT_BRANCH="$(git -C "$TARGET_PATH" branch --show-current)"
    [[ "$WT_BRANCH" == "$BRANCH" ]] || fail "Worktree verification failed: expected '$BRANCH', got '$WT_BRANCH'."

    ENV_IN_MAIN="$(get_untracked_env_files "$MAIN_ROOT")"
    ENV_COPIED=""
    if [[ "$COPY_ENV" == "true" && -n "$ENV_IN_MAIN" ]]; then
      IFS=';' read -r -a ENV_ARR <<< "$ENV_IN_MAIN"
      for env_name in "${ENV_ARR[@]}"; do
        [[ -n "$env_name" ]] || continue
        if [[ -f "$MAIN_ROOT/$env_name" && ! -e "$TARGET_PATH/$env_name" ]]; then
          cp "$MAIN_ROOT/$env_name" "$TARGET_PATH/$env_name"
          ENV_COPIED="${ENV_COPIED:+$ENV_COPIED;}$env_name"
        fi
      done
    fi

    HAS_SUB_WT="false"
    [[ -f "$TARGET_PATH/.gitmodules" ]] && HAS_SUB_WT="true"
    SUB_INIT_DONE="false"
    if [[ "$INIT_SUBMODULES" == "true" && "$HAS_SUB_WT" == "true" ]]; then
      git -C "$TARGET_PATH" submodule update --init --recursive
      SUB_INIT_DONE="true"
    fi

    echo "MAIN_ROOT=$MAIN_ROOT"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BRANCH=$BRANCH"
    echo "WORKTREE_PATH=$(normalize_path "$TARGET_PATH")"
    echo "BASE_COMMIT=$(git -C "$TARGET_PATH" rev-parse --short HEAD)"
    echo "RECOMMENDED_MERGE=$META_RECOMMENDED"
    echo "HAS_WORKFLOWS=$(has_workflows "$TARGET_PATH")"
    echo "PR_TEMPLATE=$(find_pr_template "$TARGET_PATH")"
    echo "HAS_SUBMODULES=$HAS_SUB_WT"
    echo "SUBMODULES_INITIALIZED=$SUB_INIT_DONE"
    echo "ENV_FILES_IN_MAIN=$ENV_IN_MAIN"
    echo "ENV_FILES_COPIED=$ENV_COPIED"
    ;;

  sync)
    WT_ARG=""; BASE_ARG=""; POSITIONAL=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --worktree-path|-WorktreePath) WT_ARG="${2:-}"; shift 2 ;;
        --base-branch|--base|-BaseBranch) BASE_ARG="${2:-}"; shift 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
      esac
    done
    WT_PATH="${WT_ARG:-${POSITIONAL[0]:-}}"
    BASE_REQ="${BASE_ARG:-${POSITIONAL[1]:-}}"
    [[ -n "$WT_PATH" ]] || fail "Usage: wt-flow.sh sync <worktree-path> [base-branch]"

    MAIN_ROOT="$(get_primary_repo_root)"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    NORM_WT="$(normalize_path "$WT_PATH")"
    ! paths_equal "$NORM_WT" "$MAIN_ROOT" || fail "Refusing to rebase primary repo root ($MAIN_ROOT)."
    is_registered_worktree "$MAIN_ROOT" "$NORM_WT" || fail "Path '$NORM_WT' is not a registered Git worktree."

    if git_path_exists "$NORM_WT" "rebase-merge" || git_path_exists "$NORM_WT" "rebase-apply"; then
      fail "Worktree '$NORM_WT' already has a rebase in progress. Resolve and run 'wt-flow continue' or 'git rebase --abort'."
    fi
    WT_DIRTY="$(git -C "$NORM_WT" status --porcelain)"
    [[ -z "$WT_DIRTY" ]] || fail "Worktree '$NORM_WT' has uncommitted changes. Commit or clean them before syncing."

    git -C "$MAIN_ROOT" fetch origin "$BASE_BRANCH" >/dev/null 2>&1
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

  continue)
    WT_ARG=""; BASE_ARG=""; POSITIONAL=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --worktree-path|-WorktreePath) WT_ARG="${2:-}"; shift 2 ;;
        --base-branch|--base|-BaseBranch) BASE_ARG="${2:-}"; shift 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
      esac
    done
    WT_PATH="${WT_ARG:-${POSITIONAL[0]:-}}"
    BASE_REQ="${BASE_ARG:-${POSITIONAL[1]:-}}"
    [[ -n "$WT_PATH" ]] || fail "Usage: wt-flow.sh continue <worktree-path> [base-branch]"

    MAIN_ROOT="$(get_primary_repo_root)"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    NORM_WT="$(normalize_path "$WT_PATH")"
    ! paths_equal "$NORM_WT" "$MAIN_ROOT" || fail "Refusing to run rebase --continue on primary repo root ($MAIN_ROOT)."
    is_registered_worktree "$MAIN_ROOT" "$NORM_WT" || fail "Path '$NORM_WT' is not a registered Git worktree."

    if ! git_path_exists "$NORM_WT" "rebase-merge" && ! git_path_exists "$NORM_WT" "rebase-apply"; then
      fail "No rebase in progress in '$NORM_WT'."
    fi

    UNMERGED="$(git -C "$NORM_WT" diff --name-only --diff-filter=U || true)"
    if [[ -n "$UNMERGED" ]]; then
      UNMERGED_LIST="$(printf '%s\n' "$UNMERGED" | awk 'NF { if (n++) printf ", "; printf "%s", $0 }')"
      fail "Unstaged/unmerged files remain ('git add' resolved files first): $UNMERGED_LIST"
    fi

    MARKER_OUT=""
    if ! MARKER_OUT="$(git -C "$NORM_WT" diff --cached --check 2>&1)"; then
      if printf '%s\n' "$MARKER_OUT" | grep -qi "leftover conflict marker"; then
        fail "Leftover conflict markers detected in staged changes:\n$MARKER_OUT"
      fi
    fi

    if git -C "$NORM_WT" -c core.editor=true -c merge.conflictStyle=diff3 rebase --continue >/dev/null 2>&1; then
      echo "SYNC_STATUS=REBASED"
      echo "BASE_BRANCH=$BASE_BRANCH"
      echo "HEAD_COMMIT=$(git -C "$NORM_WT" rev-parse --short HEAD)"
      echo "CONFLICT_FILES="
      exit 0
    fi

    if git_path_exists "$NORM_WT" "rebase-merge" || git_path_exists "$NORM_WT" "rebase-apply"; then
      CONFLICTS="$(git -C "$NORM_WT" diff --name-only --diff-filter=U || true)"
      COUNT="$(printf '%s\n' "$CONFLICTS" | awk 'NF { c++ } END { print c+0 }')"
      if (( COUNT > 0 )); then
        LIST="$(printf '%s\n' "$CONFLICTS" | awk 'NF { if (n++) printf ";"; printf "%s", $0 }')"
        echo "SYNC_STATUS=CONFLICT"
        echo "BASE_BRANCH=$BASE_BRANCH"
        echo "CONFLICT_COUNT=$COUNT"
        echo "CONFLICT_FILES=$LIST"
        exit 2
      fi
    fi

    fail "git rebase --continue failed unexpectedly."
    ;;

  wait-ci)
    PR_ARG=""; TIMEOUT_SEC=1800; POLL_SEC=10; GRACE_SEC=20; POSITIONAL=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --pr|-Pr) PR_ARG="${2:-}"; shift 2 ;;
        --timeout|-TimeoutSeconds) TIMEOUT_SEC="${2:-1800}"; shift 2 ;;
        --poll|-PollSeconds) POLL_SEC="${2:-10}"; shift 2 ;;
        --grace|-InitialGraceSeconds) GRACE_SEC="${2:-20}"; shift 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
      esac
    done
    PR_REF="${PR_ARG:-${POSITIONAL[0]:-}}"
    [[ -n "$PR_REF" ]] || fail "Usage: wt-flow.sh wait-ci <pr> [--timeout <sec>] [--poll <sec>] [--grace <sec>]"
    for seconds in "$TIMEOUT_SEC" "$POLL_SEC" "$GRACE_SEC"; do
      [[ "$seconds" =~ ^(0|[1-9][0-9]{0,8})$ ]] || fail "Expected a nonnegative duration in seconds."
    done
    (( POLL_SEC > 0 )) || fail "Poll interval must be positive."

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    HAS_WF="$(has_workflows "$MAIN_ROOT")"
    START_TS="$(date +%s)"
    DEADLINE=$(( START_TS + TIMEOUT_SEC ))
    if [[ "$HAS_WF" == "true" ]]; then
      GRACE_DEADLINE=$(( START_TS + GRACE_SEC ))
    else
      GRACE_DEADLINE=$(( START_TS + 5 ))
    fi
    SHORT_SLEEP=$(( POLL_SEC < 3 ? POLL_SEC : 3 ))

    cd "$MAIN_ROOT"
    while true; do
      ERR_FILE="$(mktemp)"
      OUT=""
      CODE=0
      OUT="$(gh pr checks "$PR_REF" --json bucket,name,link,workflow \
        -q '[length, ([.[] | select(.bucket=="pending")] | length), ([.[] | select(.bucket=="pass" or .bucket=="skipping")] | length), ([.[] | select(.bucket=="fail" or .bucket=="cancel")] | length), ([.[] | select(.bucket=="fail" or .bucket=="cancel") | (if (.workflow // "") != "" then .workflow + "/" + .name else .name end)] | join(";")), ([.[] | select(.bucket=="fail" or .bucket=="cancel") | (.link // "")] | unique | join(";")), ([.[] | select(.bucket=="pending") | (if (.workflow // "") != "" then .workflow + "/" + .name else .name end)] | join(";"))] | @tsv' 2>"$ERR_FILE")" || CODE=$?
      ERR_MSG="$(cat "$ERR_FILE")"
      rm -f "$ERR_FILE"

      if [[ "$CODE" == 1 && -z "$OUT" ]] && grep -qiE '^no checks reported( on .*)?$' <<< "$ERR_MSG"; then
        TOTAL=0
      else
        [[ -n "$OUT" && "$CODE" =~ ^(0|1|8)$ ]] || fail "gh pr checks '$PR_REF' failed (exit $CODE): $ERR_MSG"
        # Tabs are IFS whitespace. Use a non-whitespace delimiter so empty names/links stay in place.
        IFS=$'\x1f' read -r TOTAL PENDING PASSED FAILED FAILED_NAMES FAILED_LINKS PENDING_NAMES <<< "${OUT//$'\t'/$'\x1f'}"
        for count in "$TOTAL" "$PENDING" "$PASSED" "$FAILED"; do
          [[ "$count" =~ ^(0|[1-9][0-9]*)$ ]] || fail "Invalid check summary from gh."
        done
        (( TOTAL == PENDING + PASSED + FAILED && (PASSED != TOTAL || CODE == 0) )) \
          || fail "Unexpected check status from gh. Refusing to report success."
      fi

      NOW="$(date +%s)"
      if (( TOTAL == 0 )); then
        if (( DEADLINE < GRACE_DEADLINE && NOW >= DEADLINE )); then
          echo "CI_STATUS=TIMEOUT"
          echo "TOTAL_CHECKS=0"
          echo "PENDING_COUNT=0"
          echo "PENDING_CHECKS="
          exit 4
        fi
        if (( NOW < GRACE_DEADLINE )); then
          UNTIL=$(( DEADLINE < GRACE_DEADLINE ? DEADLINE : GRACE_DEADLINE ))
          sleep "$(( SHORT_SLEEP < UNTIL - NOW ? SHORT_SLEEP : UNTIL - NOW ))"
          continue
        fi
        echo "CI_STATUS=NO_CHECKS"
        echo "TOTAL_CHECKS=0"
        echo "PASSED_COUNT=0"
        echo "FAILED_COUNT=0"
        echo "FAILED_CHECKS="
        echo "FAILED_RUN_IDS="
        exit 0
      fi

      if (( PENDING == 0 )); then
        if (( FAILED > 0 )); then
          RUN_IDS="$(printf '%s' "$FAILED_LINKS" | tr ';' '\n' | sed -nE 's|.*/actions/runs/([0-9]+).*|\1|p' | awk 'NF && !seen[$0]++ { if (n++) printf ";"; printf "%s", $0 }')"
          echo "CI_STATUS=FAIL"
          echo "TOTAL_CHECKS=$TOTAL"
          echo "PASSED_COUNT=$PASSED"
          echo "FAILED_COUNT=$FAILED"
          echo "FAILED_CHECKS=$FAILED_NAMES"
          echo "FAILED_RUN_IDS=$RUN_IDS"
          echo "FAILED_LINKS=$FAILED_LINKS"
          exit 3
        fi

        echo "CI_STATUS=PASS"
        echo "TOTAL_CHECKS=$TOTAL"
        echo "PASSED_COUNT=$PASSED"
        echo "FAILED_COUNT=0"
        echo "FAILED_CHECKS="
        echo "FAILED_RUN_IDS="
        exit 0
      fi

      if (( NOW >= DEADLINE )); then
        echo "CI_STATUS=TIMEOUT"
        echo "TOTAL_CHECKS=$TOTAL"
        echo "PENDING_COUNT=$PENDING"
        echo "PENDING_CHECKS=$PENDING_NAMES"
        exit 4
      fi

      sleep "$(( POLL_SEC < DEADLINE - NOW ? POLL_SEC : DEADLINE - NOW ))"
    done
    ;;

  finish)
    FORCE="false"; SWITCH_TO_BASE="false"; PR_ARG=""; WT_ARG=""; BRANCH_ARG=""; BASE_ARG=""; POSITIONAL=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --force|-f|-Force) FORCE="true"; shift ;;
        --switch-to-base|-SwitchToBase) SWITCH_TO_BASE="true"; shift ;;
        --pr|-Pr) PR_ARG="${2:-}"; shift 2 ;;
        --worktree-path|-WorktreePath) WT_ARG="${2:-}"; shift 2 ;;
        --branch|-Branch) BRANCH_ARG="${2:-}"; shift 2 ;;
        --base-branch|--base|-BaseBranch) BASE_ARG="${2:-}"; shift 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
      esac
    done
    PR_REF="${PR_ARG:-${POSITIONAL[0]:-}}"
    WT_PATH="${WT_ARG:-${POSITIONAL[1]:-}}"
    BRANCH="${BRANCH_ARG:-${POSITIONAL[2]:-}}"
    BASE_REQ="${BASE_ARG:-${POSITIONAL[3]:-}}"
    [[ -n "$PR_REF" && -n "$WT_PATH" && -n "$BRANCH" ]] \
      || fail "Usage: wt-flow.sh finish <pr> <worktree-path> <branch> [base-branch] [--switch-to-base] [--force]"

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Refusing to delete base branch '$BASE_BRANCH'."
    NORM_WT="$(normalize_path "$WT_PATH")"
    ! paths_equal "$NORM_WT" "$MAIN_ROOT" || fail "Refusing to remove primary repo root ($MAIN_ROOT)."

    cd "$MAIN_ROOT"
    HEAD_OID="$(worktree_head "$MAIN_ROOT" "$NORM_WT" "$BRANCH")"
    REPO_URL="$(gh repo view --json url -q .url)"
    PR_TSV="$(gh pr view "$PR_REF" --json state,url,headRefName,baseRefName,headRefOid,isCrossRepository,mergeCommit \
      -q '[.state, .url, .headRefName, .baseRefName, .headRefOid, (.isCrossRepository | tostring), (.mergeCommit.oid // "")] | @tsv')"
    IFS=$'\t' read -r PR_STATE PR_URL PR_HEAD PR_BASE PR_OID PR_FORK MERGE_COMMIT <<< "$PR_TSV"
    [[ "$PR_STATE" == "MERGED" ]] || fail "PR '$PR_REF' is '$PR_STATE' (expected 'MERGED'). Refusing cleanup."
    [[ -n "$REPO_URL" && "$PR_URL" == "$REPO_URL"/pull/* && "$PR_HEAD" == "$BRANCH" &&
       "$PR_BASE" == "$BASE_BRANCH" && "$PR_OID" == "$HEAD_OID" && "$PR_FORK" == "false" ]] \
      || fail "PR '$PR_REF' does not match this repository, base, branch and worktree head. Refusing cleanup."

    WORKTREE_REMOVED="$(remove_registered_worktree "$MAIN_ROOT" "$NORM_WT" "$FORCE" "false" "$BASE_BRANCH")"
    git -C "$MAIN_ROOT" worktree prune

    LOCAL_DELETED="false"
    if [[ "$(git -C "$MAIN_ROOT" rev-parse --verify "refs/heads/$BRANCH")" == "$HEAD_OID" ]]; then
      git -C "$MAIN_ROOT" branch -D "$BRANCH" >/dev/null 2>&1
      LOCAL_DELETED="true"
    fi

    REMOTE_DELETED="false"
    if remove_matching_remote "$MAIN_ROOT" "$BRANCH" "$HEAD_OID"; then REMOTE_DELETED="true"; fi

    sync_primary_after_merge "$MAIN_ROOT" "$BASE_BRANCH" "$SWITCH_TO_BASE"

    echo "PR_STATE=MERGED"
    echo "PR_URL=$PR_URL"
    echo "MERGE_COMMIT=$MERGE_COMMIT"
    echo "WORKTREE_REMOVED=$WORKTREE_REMOVED"
    echo "LOCAL_BRANCH_DELETED=$LOCAL_DELETED"
    echo "REMOTE_BRANCH_DELETED=$REMOTE_DELETED"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BASE_COMMIT=$SYNC_BASE_COMMIT"
    echo "BASE_SYNCED=$SYNC_BASE_SYNCED"
    echo "ACTIVE_BRANCH=$SYNC_ACTIVE_BRANCH"
    echo "SWITCHED_TO_BASE=$SYNC_SWITCHED_TO_BASE"
    ;;

  abort)
    FORCE="false"; INCLUDE_REMOTE="false"; WT_ARG=""; BRANCH_ARG=""; BASE_ARG=""; POSITIONAL=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --force|-f|-Force) FORCE="true"; shift ;;
        --include-remote|-IncludeRemote) INCLUDE_REMOTE="true"; shift ;;
        --worktree-path|-WorktreePath) WT_ARG="${2:-}"; shift 2 ;;
        --branch|-Branch) BRANCH_ARG="${2:-}"; shift 2 ;;
        --base-branch|--base|-BaseBranch) BASE_ARG="${2:-}"; shift 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
      esac
    done
    WT_PATH="${WT_ARG:-${POSITIONAL[0]:-}}"
    BRANCH="${BRANCH_ARG:-${POSITIONAL[1]:-}}"
    BASE_REQ="${BASE_ARG:-${POSITIONAL[2]:-}}"
    [[ -n "$WT_PATH" && -n "$BRANCH" ]] || fail "Usage: wt-flow.sh abort <worktree-path> <branch> [base-branch] [--include-remote] [--force]"

    MAIN_ROOT="$(get_primary_repo_root)"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    [[ "$BRANCH" != "$BASE_BRANCH" ]] || fail "Refusing to abort/delete base branch '$BASE_BRANCH'."
    NORM_WT="$(normalize_path "$WT_PATH")"
    ! paths_equal "$NORM_WT" "$MAIN_ROOT" || fail "Refusing to remove primary repo root ($MAIN_ROOT)."

    cd "$MAIN_ROOT"
    HEAD_OID="$(worktree_head "$MAIN_ROOT" "$NORM_WT" "$BRANCH")"
    remove_registered_worktree "$MAIN_ROOT" "$NORM_WT" "$FORCE" "true" "$BASE_BRANCH" >/dev/null
    git -C "$MAIN_ROOT" worktree prune

    LOCAL_DELETED="false"
    if [[ "$(git -C "$MAIN_ROOT" rev-parse --verify "refs/heads/$BRANCH")" == "$HEAD_OID" ]]; then
      if [[ "$FORCE" == "true" ]]; then git -C "$MAIN_ROOT" branch -D "$BRANCH" >/dev/null 2>&1; else git -C "$MAIN_ROOT" branch -d "$BRANCH" >/dev/null 2>&1; fi
      LOCAL_DELETED="true"
    fi

    PR_CLOSED="false"
    REMOTE_DELETED="false"
    if [[ "$INCLUDE_REMOTE" == "true" ]]; then
      if command -v gh >/dev/null 2>&1; then
        PR_ROW="$(gh pr list --head "$BRANCH" --base "$BASE_BRANCH" --state open --json number,headRefOid,isCrossRepository \
          -q '.[0] | select(.isCrossRepository == false) | [.number,.headRefOid] | @tsv' 2>/dev/null || true)"
        IFS=$'\t' read -r OPEN_PR OPEN_OID <<< "$PR_ROW"
        if [[ "$OPEN_PR" =~ ^[0-9]+$ && "$OPEN_OID" == "$HEAD_OID" ]]; then
          gh pr close "$OPEN_PR" >/dev/null 2>&1 && PR_CLOSED="true" || true
        fi
      fi
      if remove_matching_remote "$MAIN_ROOT" "$BRANCH" "$HEAD_OID"; then REMOTE_DELETED="true"; fi
    fi

    echo "ABORTED=true"
    echo "WORKTREE_REMOVED=$NORM_WT"
    echo "BRANCH_DELETED=$BRANCH"
    echo "LOCAL_BRANCH_DELETED=$LOCAL_DELETED"
    echo "REMOTE_BRANCH_DELETED=$REMOTE_DELETED"
    echo "PR_CLOSED=$PR_CLOSED"
    ;;

  cleanup)
    FORCE="false"; SWITCH_TO_BASE="false"; BASE_REQ=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --force|-f|-Force) FORCE="true"; shift ;;
        --switch-to-base|-SwitchToBase) SWITCH_TO_BASE="true"; shift ;;
        --base-branch|--base|-BaseBranch) BASE_REQ="${2:-}"; shift 2 ;;
        *) BASE_REQ="$1"; shift ;;
      esac
    done

    MAIN_ROOT="$(get_primary_repo_root)"
    assert_preflight "$MAIN_ROOT"
    BASE_BRANCH="$(resolve_base_branch "$MAIN_ROOT" "$BASE_REQ")"
    WORKTREES_ROOT="$(normalize_path "$MAIN_ROOT/.worktrees")"

    cd "$MAIN_ROOT"
    CLEANED_COUNT=0
    CLEANED_LIST=""
    SKIPPED_LIST=""

    while IFS=$'\t' read -r WT_ITEM BR_ITEM; do
      [[ -n "$WT_ITEM" ]] || continue
      NORM_ITEM="$(normalize_path "$WT_ITEM")"
      paths_equal "$NORM_ITEM" "$MAIN_ROOT" && continue
      path_starts_with "$NORM_ITEM" "$WORKTREES_ROOT" || continue

      if [[ -z "$BR_ITEM" || "$BR_ITEM" == "$BASE_BRANCH" ]]; then
        SKIPPED_LIST="${SKIPPED_LIST:+$SKIPPED_LIST;}$NORM_ITEM(detached-or-base)"
        continue
      fi

      MERGED_OID="$(gh pr list --head "$BR_ITEM" --base "$BASE_BRANCH" --state merged --limit 1 --json headRefOid,isCrossRepository \
        -q '.[0] | select(.isCrossRepository == false) | .headRefOid // ""' 2>/dev/null || true)"
      if [[ -z "$MERGED_OID" ]]; then
        SKIPPED_LIST="${SKIPPED_LIST:+$SKIPPED_LIST;}$BR_ITEM(not-merged)"
        continue
      fi
      if [[ ! -d "$NORM_ITEM" || "$(worktree_head "$MAIN_ROOT" "$NORM_ITEM" "$BR_ITEM")" != "$MERGED_OID" ]]; then
        SKIPPED_LIST="${SKIPPED_LIST:+$SKIPPED_LIST;}$BR_ITEM(head-mismatch)"
        continue
      fi

      if [[ -d "$NORM_ITEM" && "$FORCE" != "true" ]]; then
        if [[ -n "$(git -C "$NORM_ITEM" status --porcelain)" ]]; then
          SKIPPED_LIST="${SKIPPED_LIST:+$SKIPPED_LIST;}$BR_ITEM(dirty)"
          continue
        fi
      fi

      remove_registered_worktree "$MAIN_ROOT" "$NORM_ITEM" "$FORCE" "false" "$BASE_BRANCH" >/dev/null
      if [[ "$(git -C "$MAIN_ROOT" rev-parse --verify "refs/heads/$BR_ITEM")" == "$MERGED_OID" ]]; then
        git -C "$MAIN_ROOT" branch -D "$BR_ITEM" >/dev/null 2>&1
      fi
      remove_matching_remote "$MAIN_ROOT" "$BR_ITEM" "$MERGED_OID" || true
      CLEANED_COUNT=$(( CLEANED_COUNT + 1 ))
      CLEANED_LIST="${CLEANED_LIST:+$CLEANED_LIST;}$BR_ITEM"
    done < <(git -C "$MAIN_ROOT" worktree list --porcelain | awk '
      /^worktree / { if (wt != "") print wt "\t" br; wt = substr($0, 10); br = "" }
      /^branch refs\/heads\// { br = substr($0, 19) }
      END { if (wt != "") print wt "\t" br }
    ')

    git -C "$MAIN_ROOT" worktree prune
    sync_primary_after_merge "$MAIN_ROOT" "$BASE_BRANCH" "$SWITCH_TO_BASE"

    echo "CLEANED_COUNT=$CLEANED_COUNT"
    echo "CLEANED_BRANCHES=$CLEANED_LIST"
    echo "SKIPPED=$SKIPPED_LIST"
    echo "BASE_BRANCH=$BASE_BRANCH"
    echo "BASE_COMMIT=$SYNC_BASE_COMMIT"
    echo "BASE_SYNCED=$SYNC_BASE_SYNCED"
    echo "ACTIVE_BRANCH=$SYNC_ACTIVE_BRANCH"
    ;;

  *)
    fail "Unknown action '$ACTION'. Expected: preflight, start, sync, continue, wait-ci, finish, abort, cleanup"
    ;;
esac
