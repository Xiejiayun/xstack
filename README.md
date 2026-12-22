# xstack

Personal engineering toolkit and reusable Agent Skills (compatible with **Antigravity**, **OpenAI Codex**, and **GitHub Copilot**).

## Installation

Install directly via the [Skills CLI](https://skills.sh/) (`npx skills`) — works across **Antigravity**, **OpenAI Codex**, **GitHub Copilot**, and other Agent Skills–compatible tools:

```bash
# Install all skills globally (interactive agent selection)
npx skills add Xiejiayun/xstack -g

# Non-interactive global install for all detected agents
npx skills add Xiejiayun/xstack -g -y

# Install a specific skill globally
npx skills add Xiejiayun/xstack --skill worktree-autopilot -g
npx skills add Xiejiayun/xstack --skill quality-autopilot --skill worktree-autopilot -g
npx skills add Xiejiayun/xstack --skill imagegen -g

# Install into the current project only
npx skills add Xiejiayun/xstack
```

### Managing Installed Skills

```bash
# List available skills in this repository
npx skills add Xiejiayun/xstack --list

# Update globally installed skills to the latest version
npx skills update -g

# Remove a globally installed skill
npx skills remove worktree-autopilot -g
```

## Structure

```text
xstack/
├── skills/                         # Canonical skills directory (single source of truth)
│   ├── imagegen/
│   │   ├── SKILL.md                # Multi-provider image generation & editing protocol
│   │   └── scripts/
│   │       ├── imagegen.mjs        # Zero-dependency Node >=20 core engine
│   │       ├── imagegen.ps1        # Windows / cross-platform PowerShell helper
│   │       └── imagegen.sh         # macOS / Linux / Git Bash helper
│   ├── quality-autopilot/
│   │   ├── SKILL.md                # Iterative quality review and delivery
│   │   ├── references/             # Review guide and runbook
│   │   └── scripts/audit.mjs       # Resumable journal and Markdown reports
│   └── worktree-autopilot/
│       ├── SKILL.md                # Skill instructions & workflow protocol
│       └── scripts/
│           ├── wt-flow.ps1         # Windows / cross-platform PowerShell helper
│           └── wt-flow.sh          # macOS / Linux / Git Bash helper
├── tests/                          # Cross-platform integration tests (offline mocks)
│   ├── test-imagegen.ps1           # PowerShell imagegen test suite
│   ├── test-imagegen.sh            # Bash imagegen test suite
│   ├── test-quality-autopilot.mjs  # Offline delivery and recovery tests
│   ├── test-wt-flow.ps1            # PowerShell wt-flow test suite
│   └── test-wt-flow.sh             # Bash wt-flow test suite
├── .github/workflows/ci.yml        # Multi-OS CI matrix (Ubuntu, macOS, Windows)
├── .agents/skills.json             # Auto-discovery config for Antigravity
├── .vscode/settings.json           # Auto-discovery config for VS Code GitHub Copilot
├── AGENTS.md                       # Shared instructions for Codex, Copilot, and Antigravity
└── scripts/
    ├── setup-skills.ps1            # One-time local junction setup (Windows)
    └── setup-skills.sh             # One-time local symlink setup (macOS / Linux)
```

## Available Skills

### `quality-autopilot`

[Audit a GitHub repository](skills/quality-autopilot/SKILL.md) from current `main`, rank findings
by impact and deliver verified fixes one PR at a time with `worktree-autopilot`. Repeat E2E and
review on refreshed main. The [runbook](skills/quality-autopilot/references/runbook.md) covers
recovery, the run-wide cap of 200 PRs and separate `resolved.md` and `unresolved.md` reports.
The journal checks Git and GitHub evidence. Publishing and merging require user authorization.
Use `init 0` for a report-only review. The cap can be lowered mid-run. `report zh` generates
Chinese reports. Related symptoms, platform fixes and regression tests share a PR.

Requires Node.js 20+, Git, GitHub CLI and the sibling `worktree-autopilot` skill for delivery.

Example request with a small budget

> Use $quality-autopilot to audit main, fix up to three root causes in separate PRs,
> merge after checks, rerun E2E on the latest main and report any remaining issues.

### `worktree-autopilot`

Autonomous end-to-end feature delivery using Git worktrees and GitHub PRs:

1. **Preflight & Environment Detection (`preflight` / `start`)**: Verifies `git` + `gh` authentication, auto-excludes `.worktrees/` via `.git/info/exclude`, detects repository merge policies (`squash` / `rebase` / `merge`), PR templates, GitHub Actions workflows, submodules, and untracked `.env*` files (with optional `-CopyEnv` / `-InitSubmodules`).
2. **Strict Worktree Isolation**: Creates `.worktrees/<branch-slug>` (`core.longpaths=true`) from latest `origin/main` without touching or switching your primary working tree.
3. **Proactive Rebase & Conflict Resolution (`sync` / `continue`)**: Rebases onto `origin/main` with `diff3` conflict markers, returning structured `CONFLICT_FILES` (exit code `2`) and enforcing marker-free `continue` steps.
4. **Quiet CI Polling & Policy-Aware Merge (`wait-ci`)**: Polls `gh pr checks` with workflow registration grace windows and zero `--watch` terminal spam, supports **Review-Only Mode** and parallel **Subagent Delegation**, and merges using the repo's allowed strategy.
5. **Non-Disruptive Cleanup (`finish` / `cleanup` / `abort`)**: Stops Windows `fsmonitor` locks, removes merged worktrees and local/remote branches, and fast-forwards `main` in the background without switching away from any active feature branch in your primary checkout.

**Prerequisites**: `git` and authenticated GitHub CLI (`gh auth login`).

### `imagegen`

Multi-provider raster image generation and editing (`png`, `webp`, `jpeg`) via a unified cross-platform CLI:

1. **Multi-Provider Auto-Detection (`auto` | `aerial` | `openai-compatible` | `gemini`)**: Automatically probes local `@jiayunxie/aerial` loopback proxy (`http://127.0.0.1:18181`, bypassing `HTTP_PROXY`/`HTTPS_PROXY` and dynamically discovering catalog routes like `gpt-image-2.5-flare`), or falls back seamlessly to OpenAI-compatible gateways (`OPENAI_API_KEY` / `IMAGEGEN_BASE_URL`) and Google Gemini (`GEMINI_API_KEY` / `GOOGLE_API_KEY`).
2. **Generate & Multi-Image Edit (`generate` / `edit`)**: Supports transparent/opaque backgrounds, `png`/`webp`/`jpeg` output formats, single/multi-image reference uploads (`image` & `image[]` with automatic `400`/`422` fallback), optional PNG alpha inpainting masks, and Gemini `generateContent` `inlineData` inputs/outputs.
3. **Safe Output & Secret Hygiene**: Defaults to `<os.tmpdir()>/imagegen/` (or `$IMAGEGEN_OUT_DIR`) when `-Out` / `--out` is omitted, enforces exclusive writes (`wx`) unless `-Force` / `--force` is passed, validates PNG/WebP/JPEG magic bytes before saving, and scrubs API keys from `stderr`.

**Prerequisites**: Node.js `>= 20` plus any supported provider (local `aerial`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, or custom `IMAGEGEN_BASE_URL`).

## Cross-Agent Setup (Codex / Antigravity / GitHub Copilot)

- **Antigravity**: Works automatically out of the box via `.agents/skills.json`.
- **GitHub Copilot (VS Code)**: Works automatically out of the box via `.vscode/settings.json`.
- **OpenAI Codex & GitHub Copilot CLI**: Run once after cloning to link `.agents/skills` and `.github/skills` to `skills/` (gitignored, no admin privileges needed on Windows):

```powershell
# Windows (PowerShell)
./scripts/setup-skills.ps1
```

```bash
# macOS / Linux
bash ./scripts/setup-skills.sh
```

## Running Tests

```sh
node --test tests/test-quality-autopilot.mjs
```

```powershell
# PowerShell (Windows / macOS / Linux)
pwsh -NoProfile -ExecutionPolicy Bypass -File ./tests/test-wt-flow.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File ./tests/test-imagegen.ps1
```

```bash
# Bash (macOS / Linux / Git Bash)
bash ./tests/test-wt-flow.sh
bash ./tests/test-imagegen.sh
```
