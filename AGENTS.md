# Repository Agent Instructions

## Canonical Skills Directory

This repository stores all Agent Skills (following the open `SKILL.md` standard) in the root `skills/` directory.

- **Antigravity**: Automatically discovers `skills/` via `.agents/skills.json`.
- **GitHub Copilot (VS Code)**: Automatically discovers `skills/` via `.vscode/settings.json` (`chat.agentSkillsLocations`).
- **OpenAI Codex & GitHub Copilot CLI**: Auto-discover `.agents/skills/` and `.github/skills/`. Run `./scripts/setup-skills.ps1` (Windows) or `bash ./scripts/setup-skills.sh` (macOS/Linux) once after cloning to create local directory links to `skills/`.

## Verification

Whenever modifying files under `skills/worktree-autopilot/`, run the cross-platform integration test suite before committing:

- **PowerShell**: `pwsh -NoProfile -ExecutionPolicy Bypass -File ./tests/test-wt-flow.ps1` (or `powershell`)
- **Bash**: `bash ./tests/test-wt-flow.sh`

## Available Skills

- `skills/worktree-autopilot/SKILL.md`: Autonomous isolated feature delivery — fetches latest base branch, creates an isolated Git worktree under `.worktrees/`, implements and verifies changes (with `.env` & submodule support), proactively rebases and resolves merge conflicts (`sync` + `continue`), opens a GitHub PR (respecting PR templates and optional review-only mode), quietly polls CI (`wait-ci`), merges using the repository's allowed merge strategy, cleans up worktrees/branches (`finish` / `cleanup`), and non-disruptively updates local `main` without switching away from the user's active branch.

When the user asks to develop an independent feature/fix via worktree + PR + auto-merge + cleanup (or mentions `worktree-autopilot`), read and follow `skills/worktree-autopilot/SKILL.md`.
