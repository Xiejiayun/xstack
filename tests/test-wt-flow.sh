#!/usr/bin/env bash
# End-to-end integration test suite for skills/worktree-autopilot/scripts/wt-flow.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
WT_SCRIPT="$REPO_ROOT/skills/worktree-autopilot/scripts/wt-flow.sh"

[[ -f "$WT_SCRIPT" ]] || { echo "ERROR: Script not found: $WT_SCRIPT" >&2; exit 1; }

TEMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/wt-flow-sh-test-XXXXXX")"
cleanup_tmp() {
  rm -rf "$TEMP_BASE" 2>/dev/null || true
}
trap cleanup_tmp EXIT

assert_eq() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "Assertion failed [$label]: expected '$expected', got '$actual'" >&2
    exit 1
  fi
}

get_kv() {
  local text="$1" key="$2"
  printf '%s\n' "$text" | awk -F'=' -v k="$key" '$1 == k { print substr($0, length(k) + 2); exit }'
}

# 1. Setup mock 'gh' CLI (emits stderr notices + exercises jq -q expressions via lightweight parser or real jq/gh)
MOCK_BIN="$TEMP_BASE/mock-bin"
STATE_DIR="$TEMP_BASE/mock-state"
mkdir -p "$MOCK_BIN" "$STATE_DIR"

cat > "$MOCK_BIN/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "A new release of gh is available: 2.60.0 -> 2.99.0" >&2

STATE_DIR="$MOCK_GH_STATE_DIR"
CMD="${1:-} ${2:-}"

case "$CMD" in
  "auth status")
    echo "Logged in to github.com"
    exit 0
    ;;
  "repo view")
    if [[ "${4:-}" == "url" ]]; then echo "https://github.com/example/repo"; exit 0; fi
    MERGE_MODE="rebase"
    [[ -f "$STATE_DIR/merge_mode" ]] && MERGE_MODE="$(cat "$STATE_DIR/merge_mode")"
    if [[ "$MERGE_MODE" == "squash" ]]; then
      printf 'main\ttrue\tfalse\ttrue\n'
    elif [[ "$MERGE_MODE" == "rebase" ]]; then
      printf 'main\tfalse\ttrue\ttrue\n'
    else
      printf 'main\tfalse\tfalse\ttrue\n'
    fi
    exit 0
    ;;
  "pr view")
    PR_STATE="MERGED"
    [[ -f "$STATE_DIR/pr_state" ]] && PR_STATE="$(cat "$STATE_DIR/pr_state")"
    printf '%s\thttps://github.com/example/repo/pull/42\tfeat/alpha\tmain\t%s\tfalse\tdeadbeef12345678\n' "$PR_STATE" "$(cat "$STATE_DIR/pr_head")"
    exit 0
    ;;
  "pr checks")
    CI_MODE="pass"
    [[ -f "$STATE_DIR/ci_mode" ]] && CI_MODE="$(cat "$STATE_DIR/ci_mode")"
    case "$CI_MODE" in
      none)
        echo "no checks reported on the 'feat/test' branch" >&2
        exit 1
        ;;
      unknown)
        printf '1\t0\t0\t0\t\t\t\n'
        exit 0
        ;;
      named_failure)
        printf '1\t0\t0\t1\tCI/no checks reported\t\t\n'
        exit 1
        ;;
      pending)
        printf '1\t1\t0\t0\t\t\tCI/build\n'
        exit 8
        ;;
      pending_then_pass)
        echo "pass" > "$STATE_DIR/ci_mode"
        # TOTAL PENDING PASSED FAILED FAILED_NAMES FAILED_LINKS PENDING_NAMES
        printf '1\t1\t0\t0\t\t\tCI/build\n'
        exit 8
        ;;
      fail)
        printf '1\t0\t0\t1\tCI/unit-test\thttps://github.com/example/repo/actions/runs/987654/job/2\t\n'
        exit 1
        ;;
      *)
        printf '1\t0\t1\t0\t\t\t\n'
        exit 0
        ;;
    esac
    ;;
  "pr list")
    HEAD_BR=""
    REQ_STATE=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --head) HEAD_BR="${2:-}"; shift 2 ;;
        --state) REQ_STATE="${2:-}"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ "$REQ_STATE" == "merged" && ( "$HEAD_BR" == "feat/stale-merged" || "$HEAD_BR" == "feat/reused" ) ]]; then
      git rev-parse origin/main
    elif [[ "$REQ_STATE" == "open" && "$HEAD_BR" == "feat/abort-me" ]]; then
      printf '55\t%s\n' "$(git rev-parse origin/main)"
    fi
    exit 0
    ;;
  "pr close")
    echo "${3:-}" > "$STATE_DIR/closed_pr"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_BIN/gh"

export PATH="$MOCK_BIN:$PATH"
export MOCK_GH_STATE_DIR="$STATE_DIR"

# 2. Initialize bare origin + primary repo + peer clone
ORIGIN_BARE="$TEMP_BASE/origin.git"
MAIN_REPO="$TEMP_BASE/main-repo"
PEER_REPO="$TEMP_BASE/peer-repo"

git init --bare --initial-branch=main "$ORIGIN_BARE" >/dev/null 2>&1 || {
  git init --bare "$ORIGIN_BARE" >/dev/null 2>&1
  git -C "$ORIGIN_BARE" symbolic-ref HEAD refs/heads/main
}
git clone "$ORIGIN_BARE" "$MAIN_REPO" >/dev/null 2>&1
git -C "$MAIN_REPO" checkout -B main >/dev/null 2>&1
git -C "$MAIN_REPO" config user.name "Test Bot"
git -C "$MAIN_REPO" config user.email "bot@example.com"
git -C "$MAIN_REPO" config core.autocrlf false
git -C "$MAIN_REPO" config core.safecrlf false

mkdir -p "$MAIN_REPO/.github/workflows"
echo "name: CI" > "$MAIN_REPO/.github/workflows/ci.yml"
echo "## Summary" > "$MAIN_REPO/.github/pull_request_template.md"
printf 'line1\nline2\nline3\n' > "$MAIN_REPO/app.txt"
echo ".env*" > "$MAIN_REPO/.gitignore"
git -C "$MAIN_REPO" add -A
git -C "$MAIN_REPO" commit -m "chore: initial commit" >/dev/null
git -C "$MAIN_REPO" push -u origin main >/dev/null 2>&1

# Untracked .env in MAIN_ROOT + user checks out an active WIP branch
echo "SECRET_TOKEN=abc123" > "$MAIN_REPO/.env.local"
git -C "$MAIN_REPO" checkout -b feat/user-wip-branch >/dev/null 2>&1

git clone "$ORIGIN_BARE" "$PEER_REPO" >/dev/null 2>&1
git -C "$PEER_REPO" config user.name "Peer Dev"
git -C "$PEER_REPO" config user.email "peer@example.com"
git -C "$PEER_REPO" config core.autocrlf false
git -C "$PEER_REPO" config core.safecrlf false

# Test 1: Preflight
echo "[1/6] Testing preflight..."
PRE_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" preflight)"
assert_eq "$(get_kv "$PRE_OUT" BASE_BRANCH)" "main" "preflight BASE_BRANCH"
assert_eq "$(get_kv "$PRE_OUT" PRIMARY_BRANCH)" "feat/user-wip-branch" "preflight PRIMARY_BRANCH"
assert_eq "$(get_kv "$PRE_OUT" RECOMMENDED_MERGE)" "rebase" "preflight RECOMMENDED_MERGE"
assert_eq "$(get_kv "$PRE_OUT" HAS_WORKFLOWS)" "true" "preflight HAS_WORKFLOWS"
assert_eq "$(get_kv "$PRE_OUT" PR_TEMPLATE)" ".github/pull_request_template.md" "preflight PR_TEMPLATE"
assert_eq "$(get_kv "$PRE_OUT" ENV_FILES_IN_MAIN)" ".env.local" "preflight ENV_FILES_IN_MAIN"

# Test 2: Start with --copy-env
echo "[2/6] Testing start --copy-env..."
ST_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" start feat/alpha --copy-env)"
WT_ALPHA="$(get_kv "$ST_OUT" WORKTREE_PATH)"
assert_eq "$(get_kv "$ST_OUT" ENV_FILES_COPIED)" ".env.local" "start ENV_FILES_COPIED"
[[ -f "$WT_ALPHA/.env.local" ]] || { echo "Expected .env.local in worktree" >&2; exit 1; }
git -C "$WT_ALPHA" config user.name "WT Bot"
git -C "$WT_ALPHA" config user.email "wt@example.com"
git -C "$WT_ALPHA" config core.autocrlf false
git -C "$WT_ALPHA" config core.safecrlf false

# Test 3: Sync conflict (exit 2) + continue (exit 0)
echo "[3/6] Testing sync conflict (exit 2) & continue..."
printf 'line1\nour-alpha-change\nline3\n' > "$WT_ALPHA/app.txt"
git -C "$WT_ALPHA" add app.txt
git -C "$WT_ALPHA" commit -m "feat: alpha change" >/dev/null

printf 'line1\nupstream-peer-change\nline3\n' > "$PEER_REPO/app.txt"
git -C "$PEER_REPO" add app.txt
git -C "$PEER_REPO" commit -m "feat: peer change" >/dev/null
git -C "$PEER_REPO" push origin main >/dev/null 2>&1

SY_CODE=0
SY_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" sync "$WT_ALPHA")" || SY_CODE=$?
assert_eq "$SY_CODE" "2" "sync conflict exit 2"
assert_eq "$(get_kv "$SY_OUT" SYNC_STATUS)" "CONFLICT" "sync SYNC_STATUS"
assert_eq "$(get_kv "$SY_OUT" CONFLICT_FILES)" "app.txt" "sync CONFLICT_FILES"
grep -q '|||||||' "$WT_ALPHA/app.txt" || { echo "Expected diff3 conflict marker in app.txt" >&2; exit 1; }

printf 'line1\nupstream-peer-change\nour-alpha-change\nline3\n' > "$WT_ALPHA/app.txt"
git -C "$WT_ALPHA" add app.txt
CONT_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" continue "$WT_ALPHA")"
assert_eq "$(get_kv "$CONT_OUT" SYNC_STATUS)" "REBASED" "continue SYNC_STATUS"
git -C "$WT_ALPHA" push -u origin feat/alpha >/dev/null 2>&1

# Test 4: wait-ci (pending -> pass, and fail exit 3)
echo "[4/6] Testing wait-ci polling..."
echo "pending_then_pass" > "$STATE_DIR/ci_mode"
CI_PASS="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" wait-ci 42 --poll 1 --grace 2)"
assert_eq "$(get_kv "$CI_PASS" CI_STATUS)" "PASS" "wait-ci PASS"

echo "fail" > "$STATE_DIR/ci_mode"
CI_FAIL_CODE=0
CI_FAIL="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" wait-ci 42 --poll 1 --grace 2)" || CI_FAIL_CODE=$?
assert_eq "$CI_FAIL_CODE" "3" "wait-ci fail exit 3"
assert_eq "$(get_kv "$CI_FAIL" CI_STATUS)" "FAIL" "wait-ci FAIL"
assert_eq "$(get_kv "$CI_FAIL" FAILED_RUN_IDS)" "987654" "wait-ci FAILED_RUN_IDS"

check_ci_mode() {
  local mode="$1" expected="$2" grace="$3" code=0
  echo "$mode" > "$STATE_DIR/ci_mode"
  CI_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" wait-ci 42 --timeout 0 --grace "$grace" --poll 1)" || code=$?
  assert_eq "$code" "$expected" "wait-ci $mode (grace $grace)"
}
check_ci_mode unknown 1 0
check_ci_mode named_failure 3 0
assert_eq "$(get_kv "$CI_OUT" FAILED_CHECKS)" "CI/no checks reported" "name is data"
check_ci_mode pending 4 0
assert_eq "$(get_kv "$CI_OUT" PENDING_CHECKS)" "CI/build" "pending name after empty TSV fields"
check_ci_mode none 4 30
assert_eq "$(get_kv "$CI_OUT" CI_STATUS)" "TIMEOUT" "timeout during registration"
check_ci_mode none 0 0
assert_eq "$(get_kv "$CI_OUT" CI_STATUS)" "NO_CHECKS" "registration complete"

# Test 5: finish (preserves active branch feat/user-wip-branch in MAIN_ROOT)
echo "[5/6] Testing finish non-disruptive branch preservation..."
echo "MERGED" > "$STATE_DIR/pr_state"
git -C "$MAIN_REPO" rev-parse origin/main > "$STATE_DIR/pr_head"
if (cd "$MAIN_REPO" && bash "$WT_SCRIPT" finish 42 "$WT_ALPHA" feat/alpha --force) 2>/dev/null; then
  echo "finish accepted a different PR head" >&2; exit 1
fi
[[ -d "$WT_ALPHA" ]] || { echo "Wrong head removed the worktree" >&2; exit 1; }
git -C "$WT_ALPHA" rev-parse HEAD > "$STATE_DIR/pr_head"
FIN_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" finish 42 "$WT_ALPHA" feat/alpha --force)"
assert_eq "$(get_kv "$FIN_OUT" PR_STATE)" "MERGED" "finish PR_STATE"
assert_eq "$(get_kv "$FIN_OUT" WORKTREE_REMOVED)" "true" "finish WORKTREE_REMOVED"
assert_eq "$(get_kv "$FIN_OUT" LOCAL_BRANCH_DELETED)" "true" "finish LOCAL_BRANCH_DELETED"
assert_eq "$(get_kv "$FIN_OUT" REMOTE_BRANCH_DELETED)" "true" "finish REMOTE_BRANCH_DELETED"
assert_eq "$(get_kv "$FIN_OUT" ACTIVE_BRANCH)" "feat/user-wip-branch" "finish preserved user active branch"
assert_eq "$(get_kv "$FIN_OUT" SWITCHED_TO_BASE)" "false" "finish did not switch user branch"
assert_eq "$(get_kv "$FIN_OUT" BASE_SYNCED)" "true" "finish synced local main ref"

# Test 6: abort (--include-remote) & cleanup
echo "[6/6] Testing abort (--include-remote) & cleanup..."
ST_AB="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" start feat/abort-me)"
WT_AB="$(get_kv "$ST_AB" WORKTREE_PATH)"
git -C "$WT_AB" push -u origin feat/abort-me >/dev/null 2>&1
AB_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" abort "$WT_AB" feat/abort-me --include-remote)"
assert_eq "$(get_kv "$AB_OUT" REMOTE_BRANCH_DELETED)" "true" "abort REMOTE_BRANCH_DELETED"
assert_eq "$(get_kv "$AB_OUT" PR_CLOSED)" "true" "abort PR_CLOSED"

ST_STALE="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" start feat/stale-merged)"
ST_KEEP="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" start feat/still-open)"
WT_STALE="$(get_kv "$ST_STALE" WORKTREE_PATH)"
WT_KEEP="$(get_kv "$ST_KEEP" WORKTREE_PATH)"
if (cd "$MAIN_REPO" && bash "$WT_SCRIPT" abort "$WT_KEEP" feat/stale-merged --force) 2>/dev/null; then
  echo "abort accepted a mismatched worktree and branch" >&2; exit 1
fi
ST_REUSED="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" start feat/reused)"
WT_REUSED="$(get_kv "$ST_REUSED" WORKTREE_PATH)"
git -C "$WT_REUSED" commit --allow-empty -m "work after the old PR" >/dev/null
# A peer advanced the remote branch after the local head was merged.
git -C "$WT_REUSED" push origin HEAD:refs/heads/feat/stale-merged >/dev/null 2>&1
CL_OUT="$(cd "$MAIN_REPO" && bash "$WT_SCRIPT" cleanup)"
assert_eq "$(git -C "$ORIGIN_BARE" rev-parse refs/heads/feat/stale-merged)" "$(git -C "$WT_REUSED" rev-parse HEAD)" "preserve advanced remote"
[[ -d "$WT_REUSED" ]] || { echo "cleanup removed new commits on a reused branch" >&2; exit 1; }
assert_eq "$(get_kv "$CL_OUT" CLEANED_COUNT)" "1" "cleanup CLEANED_COUNT"
assert_eq "$(get_kv "$CL_OUT" CLEANED_BRANCHES)" "feat/stale-merged" "cleanup CLEANED_BRANCHES"
[[ ! -d "$WT_STALE" ]] || { echo "Expected stale worktree to be removed" >&2; exit 1; }
[[ -d "$WT_KEEP" ]] || { echo "Expected open worktree to remain" >&2; exit 1; }

echo "ALL Bash wt-flow tests passed!"
