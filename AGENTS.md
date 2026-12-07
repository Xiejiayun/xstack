# Repository Agent Instructions

## Canonical Skills Directory

This repository stores all Agent Skills (following the open `SKILL.md` standard) in the root `skills/` directory.

- **Antigravity**: Automatically discovers `skills/` via `.agents/skills.json`.
- **GitHub Copilot (VS Code)**: Automatically discovers `skills/` via `.vscode/settings.json` (`chat.agentSkillsLocations`).
- **OpenAI Codex & GitHub Copilot CLI**: Auto-discover `.agents/skills/` and `.github/skills/`. Run `./scripts/setup-skills.ps1` (Windows) or `bash ./scripts/setup-skills.sh` (macOS/Linux) once after cloning to create local directory links to `skills/`.

## Available Skills

- `skills/worktree-autopilot/SKILL.md`: Autonomous isolated feature delivery — fetches latest `main`, creates a Git worktree under `.worktrees/`, implements and verifies changes in isolation, proactively rebases and resolves merge conflicts, opens a GitHub PR, waits for CI checks and squash-merges into `main`, cleans up the worktree and branch, and safely syncs/switches back to `main`.

When the user asks to develop an independent feature/fix via worktree + PR + auto-merge + cleanup (or mentions `worktree-autopilot`), read and follow `skills/worktree-autopilot/SKILL.md`.
