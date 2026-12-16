#!/usr/bin/env bash
# Multi-provider image generation & editing helper for imagegen (Bash).
# Usage:
#   imagegen.sh preflight [--provider <auto|aerial|openai-compatible|gemini>] [--base-url <url>] [--config-dir <dir>]
#   imagegen.sh generate --prompt <text> [--prompt-file <path>] [--out <path>] [--provider <p>] [--model <id>] ...
#   imagegen.sh edit --image <img1> [--image <img2>] [--mask <mask.png>] --prompt <text> [--out <path>] ...

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MJS_SCRIPT="$SCRIPT_DIR/imagegen.mjs"

if ! command -v node >/dev/null 2>&1; then
  echo "ERROR: Node.js ('node' >= 20) is not installed or not in PATH." >&2
  exit 1
fi

if [[ ! -f "$MJS_SCRIPT" ]]; then
  echo "ERROR: Core script not found: $MJS_SCRIPT" >&2
  exit 1
fi

# On Git Bash / MSYS2 / Cygwin on Windows, convert MJS_SCRIPT to native Windows path for win32 node.exe
if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]] && command -v cygpath >/dev/null 2>&1; then
  MJS_SCRIPT="$(cygpath -w "$MJS_SCRIPT")"
fi

exec node "$MJS_SCRIPT" "$@"
