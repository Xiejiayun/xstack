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
│   └── worktree-autopilot/
│       ├── SKILL.md                # Skill instructions
│       └── scripts/
│           ├── wt-flow.ps1         # Windows PowerShell helper
│           └── wt-flow.sh          # macOS / Linux / Git Bash helper
├── .agents/skills.json             # Auto-discovery config for Antigravity
├── .vscode/settings.json           # Auto-discovery config for VS Code GitHub Copilot
├── AGENTS.md                       # Shared instructions for Codex, Copilot, and Antigravity
└── scripts/
    ├── setup-skills.ps1            # One-time local junction setup (Windows)
    └── setup-skills.sh             # One-time local symlink setup (macOS / Linux)
```

## Available Skills

### `worktree-autopilot`

Autonomous end-to-end feature delivery using Git worktrees and GitHub PRs:

1. Fetches latest `main` without disturbing your current working tree.
2. Creates a dedicated worktree under `.worktrees/<branch-slug>` on a new branch.
3. Implements, tests, and commits changes strictly inside the worktree.
4. Proactively rebases onto `origin/main` (using `diff3` markers) and automatically resolves merge conflicts before pushing and merging, re-verifying after resolution.
5. Pushes the branch, opens a GitHub PR, waits for CI checks (if configured), and auto squash-merges into `main`.
6. Removes the worktree, deletes the local and remote feature branches, and safely switches/syncs local `main` to the latest commit (if your primary repo has uncommitted work on another branch, it updates the local `main` ref without clobbering your edits).

**Prerequisites**: `git` and authenticated GitHub CLI (`gh auth login`).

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
