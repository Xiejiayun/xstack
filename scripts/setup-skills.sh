#!/usr/bin/env bash
# Links local .agents/skills and .github/skills to the canonical root skills/ directory
# so OpenAI Codex, GitHub Copilot, and Antigravity all discover skills from one source of truth.

set -euo pipefail

FORCE="false"
if [[ "${1:-}" == "--force" || "${1:-}" == "-f" ]]; then
  FORCE="true"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
SKILLS_DIR="$REPO_ROOT/skills"

if [[ ! -d "$SKILLS_DIR" ]]; then
  echo "ERROR: Canonical skills directory not found: $SKILLS_DIR" >&2
  exit 1
fi

link_target() {
  local link_path="$1"
  local parent_dir
  parent_dir="$(dirname "$link_path")"
  mkdir -p "$parent_dir"

  if [[ -L "$link_path" ]]; then
    local existing
    existing="$(readlink "$link_path")"
    if [[ "$existing" == "../skills" ]]; then
      echo "OK (already linked): $link_path -> ../skills"
      return
    fi
    if [[ "$FORCE" == "true" ]]; then
      rm "$link_path"
    else
      echo "ERROR: Symlink '$link_path' already points to '$existing'. Re-run with --force to replace it." >&2
      exit 1
    fi
  elif [[ -e "$link_path" ]]; then
    echo "ERROR: '$link_path' already exists and is not a symlink. Remove it manually first." >&2
    exit 1
  fi

  ln -s "../skills" "$link_path"
  echo "Linked: $link_path -> ../skills"
}

link_target "$REPO_ROOT/.agents/skills"
link_target "$REPO_ROOT/.github/skills"
