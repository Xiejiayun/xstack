# Repository Agent Instructions

## Canonical Skills Directory

This repository stores all Agent Skills (following the open `SKILL.md` standard) in the root `skills/` directory.

- **Antigravity**: Automatically discovers `skills/` via `.agents/skills.json`.
- **GitHub Copilot (VS Code)**: Automatically discovers `skills/` via `.vscode/settings.json` (`chat.agentSkillsLocations`).
- **OpenAI Codex & GitHub Copilot CLI**: Auto-discover `.agents/skills/` and `.github/skills/`. Run `./scripts/setup-skills.ps1` (Windows) or `bash ./scripts/setup-skills.sh` (macOS/Linux) once after cloning to create local directory links to `skills/`.

## Verification

Whenever modifying files under `skills/` or `tests/`, run the corresponding cross-platform integration test suites before committing:

- **worktree-autopilot**:
  - **PowerShell**: `pwsh -NoProfile -ExecutionPolicy Bypass -File ./tests/test-wt-flow.ps1` (or `powershell`)
  - **Bash**: `bash ./tests/test-wt-flow.sh`
- **imagegen**:
  - **PowerShell**: `pwsh -NoProfile -ExecutionPolicy Bypass -File ./tests/test-imagegen.ps1` (or `powershell`)
  - **Bash**: `bash ./tests/test-imagegen.sh`
- **quality-autopilot**: `node --test tests/test-quality-autopilot.mjs` (Node.js 20 or later, local Git fixtures)

## Available Skills

- `skills/quality-autopilot/SKILL.md` coordinates a repository-wide quality review, severity triage, one verified fix per PR via `worktree-autopilot`, fresh-main E2E rounds and two Markdown reports. Use it for iterative audit and repair requests. Respect the user's scope and PR limit.

- `skills/worktree-autopilot/SKILL.md`: Autonomous isolated feature delivery — fetches latest base branch, creates an isolated Git worktree under `.worktrees/`, implements and verifies changes (with `.env` & submodule support), proactively rebases and resolves merge conflicts (`sync` + `continue`), opens a GitHub PR (respecting PR templates and optional review-only mode), quietly polls CI (`wait-ci`), merges using the repository's allowed merge strategy, cleans up worktrees/branches (`finish` / `cleanup`), and non-disruptively updates local `main` without switching away from the user's active branch.
- `skills/imagegen/SKILL.md`: Multi-provider raster image generation and editing (`png`, `webp`, `jpeg`) — auto-detects or routes across local Aerial (`@jiayunxie/aerial`), OpenAI-compatible Images APIs (`OPENAI_API_KEY` / `IMAGEGEN_BASE_URL`), and Google Gemini (`GEMINI_API_KEY` / `GOOGLE_API_KEY`), supporting multi-image edits, alpha masks, magic-byte validation, API-key scrubbing, and safe temp-directory or `wx` file output.

When the user asks to develop an independent feature/fix via worktree + PR + auto-merge + cleanup (or mentions `worktree-autopilot`), read and follow `skills/worktree-autopilot/SKILL.md`. When the user asks to generate, edit, restyle, or composite images (or mentions `imagegen`), read and follow `skills/imagegen/SKILL.md`.
