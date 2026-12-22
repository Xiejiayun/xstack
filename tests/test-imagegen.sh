#!/usr/bin/env bash
# End-to-end offline integration test suite for skills/imagegen/scripts/imagegen.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
IG_SCRIPT="$REPO_ROOT/skills/imagegen/scripts/imagegen.sh"

[[ -f "$IG_SCRIPT" ]] || { echo "ERROR: Script not found: $IG_SCRIPT" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "ERROR: Node.js ('node') is required for tests." >&2; exit 1; }

TEMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/imagegen-sh-test-XXXXXX")"
MOCK_PID=""

cleanup_tmp() {
  if [[ -n "$MOCK_PID" ]]; then
    kill "$MOCK_PID" >/dev/null 2>&1 || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  rm -rf "$TEMP_BASE" 2>/dev/null || true
}
trap cleanup_tmp EXIT

to_node_path() {
  local p="$1"
  if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]] && command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$p"
  else
    printf '%s' "$p"
  fi
}

assert_eq() {
  local actual="$1" expected="$2" label="$3" diag="${4:-}"
  if [[ "$actual" != "$expected" ]]; then
    echo "Assertion failed [$label]: expected '$expected', got '$actual'" >&2
    [[ -n "$diag" ]] && echo "Diagnostics: $diag" >&2
    exit 1
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "Assertion failed [$label]: secret or forbidden substring leaked!" >&2
    exit 1
  fi
}

get_kv() {
  local text="$1" key="$2"
  printf '%s\n' "$text" | tr -d '\r' | awk -F'=' -v k="$key" '$1 == k { print substr($0, length(k) + 2); exit }'
}

# Run imagegen.sh in a clean hermetic subshell (clearing all ambient provider env vars)
IG_OUT=""
IG_ERR=""
IG_CODE=0

run_ig() {
  local out_file="$TEMP_BASE/cmd.out"
  local err_file="$TEMP_BASE/cmd.err"
  : > "$out_file"
  : > "$err_file"

  local env_pairs=()
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--" ]]; then
      shift
      break
    fi
    env_pairs+=("$1")
    shift
  done

  set +e
  (
    unset IMAGEGEN_PROVIDER IMAGEGEN_BASE_URL IMAGEGEN_API_KEY IMAGEGEN_MODEL IMAGEGEN_OUT_DIR
    unset AERIAL_CONFIG_DIR AERIAL_BASE_URL AERIAL_API_KEY
    unset OPENAI_BASE_URL OPENAI_API_KEY
    unset GEMINI_BASE_URL GEMINI_API_KEY GOOGLE_API_KEY
    unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy
    for pair in "${env_pairs[@]}"; do
      export "$pair"
    done
    bash "$IG_SCRIPT" "$@"
  ) >"$out_file" 2>"$err_file"
  IG_CODE=$?
  set -e

  IG_OUT="$(tr -d '\r' < "$out_file")"
  IG_ERR="$(tr -d '\r' < "$err_file")"
}

FIXTURES_DIR="$TEMP_BASE/fixtures"
AERIAL_CFG_DIR="$TEMP_BASE/aerial-cfg"
CLOSED_AERIAL_CFG_DIR="$TEMP_BASE/aerial-closed-cfg"
AUTO_OUT_DIR="$TEMP_BASE/auto-out"
STATE_DIR="$TEMP_BASE/state"
mkdir -p "$FIXTURES_DIR" "$AERIAL_CFG_DIR" "$CLOSED_AERIAL_CFG_DIR" "$AUTO_OUT_DIR" "$STATE_DIR"

NODE_FIXTURES_DIR="$(to_node_path "$FIXTURES_DIR")"
NODE_AERIAL_CFG_DIR="$(to_node_path "$AERIAL_CFG_DIR")"
NODE_CLOSED_CFG_DIR="$(to_node_path "$CLOSED_AERIAL_CFG_DIR")"
NODE_AUTO_OUT_DIR="$(to_node_path "$AUTO_OUT_DIR")"
NODE_STATE_DIR="$(to_node_path "$STATE_DIR")"
NODE_TEMP_BASE="$(to_node_path "$TEMP_BASE")"

SECRET_AERIAL_KEY="sk-aerial-secret-bash-998877"
SECRET_OPENAI_KEY="sk-openai-secret-bash-554433"
SECRET_GEMINI_KEY="AIzaSyMockGeminiBashSecret112233"
printf '%s\n' "$SECRET_AERIAL_KEY" > "$AERIAL_CFG_DIR/api_key"

MOCK_SERVER_MJS="$TEMP_BASE/mock-server.mjs"
cp "$SCRIPT_DIR/imagegen-listener.mjs" "$TEMP_BASE/"
cat > "$MOCK_SERVER_MJS" << 'EOF'
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { startImageMock } from "./imagegen-listener.mjs";

const stateDir = process.env.MOCK_STATE_DIR;
const fixturesDir = process.env.MOCK_FIXTURES_DIR;

const pngB64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const pngBytes = Buffer.from(pngB64, "base64");
const webpBytes = Buffer.from([
  0x52, 0x49, 0x46, 0x46, 0x1a, 0x00, 0x00, 0x00,
  0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4c,
  0x0d, 0x00, 0x00, 0x00, 0x2f, 0x00, 0x00, 0x00,
  0x10, 0x07, 0x10, 0x11, 0x11, 0x88, 0x88, 0xfe,
  0x07, 0x00,
]);
const webpB64 = webpBytes.toString("base64");

fs.writeFileSync(path.join(fixturesDir, "input1.png"), pngBytes);
fs.writeFileSync(path.join(fixturesDir, "input2.png"), pngBytes);
fs.writeFileSync(path.join(fixturesDir, "mask.png"), pngBytes);

function readMode() {
  const p = path.join(stateDir, "mode.txt");
  return fs.existsSync(p) ? fs.readFileSync(p, "utf8").trim() : "normal";
}

function collectBody(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => resolve(Buffer.concat(chunks)));
  });
}

const server = http.createServer(async (req, res) => {
  const bodyBuf = await collectBody(req);
  const bodyStr = bodyBuf.toString("latin1");
  const mode = readMode();
  const u = new URL(req.url, `http://${req.headers.host}`);

  if (mode === "generation_only" && req.method === "GET" && u.pathname.endsWith("/models")) {
    res.end(JSON.stringify({
      data: [{ id: "dall-e-3", aerial: { routes: ["image_generation"] } }],
      models: [{ name: "models/imagen-4.0-generate-001" }],
    }));
    return;
  }
  if (req.method === "POST" && u.pathname === "/v1beta/models/imagen-4.0-generate-001:predict") {
    res.end(JSON.stringify({ predictions: [{ bytesBase64Encoded: pngB64 }] }));
    return;
  }

  if (req.method === "GET" && u.pathname.endsWith("/models") && mode.startsWith("catalog_")) {
    res.writeHead(mode === "catalog_down" ? 503 : 200, { "Content-Type": "application/json" });
    res.end(mode === "catalog_bad" ? "not JSON" : JSON.stringify({ data: [], models: [] }));
    return;
  }

  if (req.method === "GET" && u.pathname === "/health") {
    if (mode === "port_conflict") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ ok: true, service: "other-daemon" }));
      return;
    }
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ ok: true, service: "aerial", host: "127.0.0.1" }));
    return;
  }

  if (req.method === "GET" && u.pathname === "/v1/models") {
    if (mode === "auth_401") {
      const leaked = req.headers["authorization"] || "missing";
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: {
          message: `Invalid key provided: ${leaked}`,
          aerial: { status: "login_required" },
        },
      }));
      return;
    }
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({
      object: "list",
      data: [
        {
          id: "gpt-image-2.5-flare",
          aerial: { supported: true, routes: ["image_generation", "image_edit"] },
          supported_endpoints: ["/v1/images/generations", "/v1/images/edits"],
        },
      ],
    }));
    return;
  }

  if (req.method === "GET" && u.pathname === "/assets/generated.png") {
    res.writeHead(200, { "Content-Type": "image/png" });
    res.end(pngBytes);
    return;
  }

  if (req.method === "POST" && u.pathname === "/v1/images/generations") {
    const authHeader = req.headers["authorization"] || "";
    if (mode === "auth_401" || !authHeader.startsWith("Bearer ")) {
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: { type: "authentication_error", message: `Rejected auth header ${authHeader}` },
      }));
      return;
    }
    const parsed = JSON.parse(bodyBuf.toString("utf8"));
    fs.writeFileSync(path.join(stateDir, "last_gen_model.txt"), String(parsed.model || ""));
    fs.writeFileSync(path.join(stateDir, "last_prompt.txt"), String(parsed.prompt || ""));

    if (mode === "policy_400") {
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: {
          code: "content_policy_violation",
          message: `Blocked by safety system (caller auth=${authHeader})`,
        },
      }));
      return;
    }

    if (mode === "bad_batch") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ data: [{ b64_json: pngB64 }, { b64_json: "YmFk" }] }));
      return;
    }

    if (mode === "corrupt_bytes") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        data: [{ b64_json: Buffer.from("NOT_AN_IMAGE_PAYLOAD").toString("base64") }],
      }));
      return;
    }

    if (mode === "openai_url") {
      const origin = `http://${req.headers.host}`;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        data: [{ url: `${origin}/assets/generated.png` }],
      }));
      return;
    }

    const outFmt = parsed.output_format === "webp" ? webpB64 : pngB64;
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({
      created: 1700000000,
      output_format: parsed.output_format || "png",
      data: Array.from({ length: mode === "extra" ? 2 : 1 }, () => ({ b64_json: outFmt })),
    }));
    return;
  }

  if (req.method === "POST" && u.pathname === "/v1/images/edits") {
    const hasBracketField = bodyStr.includes('name="image[]"');
    const singleMatches = bodyStr.match(/name="image"/g) || [];
    const hasMask = bodyStr.includes('name="mask"');

    if (hasBracketField) {
      fs.writeFileSync(path.join(stateDir, "saw_bracket.txt"), "true");
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: { code: "invalid_field", message: "Unexpected field image[]; use image instead." },
      }));
      return;
    }

    fs.writeFileSync(path.join(stateDir, "edit_single_count.txt"), String(singleMatches.length));
    fs.writeFileSync(path.join(stateDir, "edit_has_mask.txt"), hasMask ? "true" : "false");

    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ data: [{ b64_json: pngB64 }] }));
    return;
  }

  if (req.method === "GET" && u.pathname === "/v1beta/models") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ models: [{ name: "models/gemini-2.5-flash-image" }] }));
    return;
  }

  if (req.method === "POST" && u.pathname.startsWith("/v1beta/models/") && u.pathname.endsWith(":generateContent")) {
    const googKey = req.headers["x-goog-api-key"] || "";
    if (!googKey || mode === "auth_401") {
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: { code: 401, status: "UNAUTHENTICATED", message: `Bad Gemini key ${googKey}` },
      }));
      return;
    }
    const parsed = JSON.parse(bodyBuf.toString("utf8"));
    const parts = parsed?.contents?.[0]?.parts || [];
    const inlineCount = parts.filter((p) => p && p.inlineData).length;
    fs.writeFileSync(path.join(stateDir, "gemini_inline_count.txt"), String(inlineCount));

    if (mode === "policy_400") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        candidates: [{ finishReason: "IMAGE_SAFETY", content: { parts: [] } }],
      }));
      return;
    }

    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({
      candidates: [
        {
          finishReason: "STOP",
          content: {
            parts: Array.from({ length: mode === "extra" ? 2 : 1 }, () => ({ inlineData: { mimeType: "image/png", data: pngB64 } })),
          },
        },
      ],
    }));
    return;
  }

  res.writeHead(404, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ error: { message: `Not found: ${u.pathname}` } }));
});

await startImageMock(server, stateDir);
EOF

MOCK_STATE_DIR="$NODE_STATE_DIR" MOCK_FIXTURES_DIR="$NODE_FIXTURES_DIR" node "$(to_node_path "$MOCK_SERVER_MJS")" &
MOCK_PID=$!

deadline=$((SECONDS + 60))
while [[ ! -f "$STATE_DIR/ports.txt" ]]; do
  if ! kill -0 "$MOCK_PID" 2>/dev/null; then
    code=0
    wait "$MOCK_PID" || code=$?
    MOCK_PID=""
    echo "ERROR: Mock server exited before startup with code $code" >&2
    exit 1
  fi
  if (( SECONDS >= deadline )); then
    echo "ERROR: Mock server did not start within 60 seconds" >&2
    exit 1
  fi
  sleep 0.1
done

read -r MOCK_PORT CLOSED_PORT < "$STATE_DIR/ports.txt"
[[ "$MOCK_PORT" =~ ^[0-9]+$ && "$CLOSED_PORT" =~ ^[0-9]+$ && "$MOCK_PORT" != "$CLOSED_PORT" ]] ||
  { echo "ERROR: Invalid mock port information" >&2; exit 1; }
MOCK_ORIGIN="http://127.0.0.1:$MOCK_PORT"

printf '{"host":"127.0.0.1","port":%s}\n' "$MOCK_PORT" > "$AERIAL_CFG_DIR/config.json"
printf '{"host":"127.0.0.1","port":%s}\n' "$CLOSED_PORT" > "$CLOSED_AERIAL_CFG_DIR/config.json"
printf 'normal\n' > "$STATE_DIR/mode.txt"

IMG1_ARG="$NODE_FIXTURES_DIR/input1.png"
IMG2_ARG="$NODE_FIXTURES_DIR/input2.png"
MASK_ARG="$NODE_FIXTURES_DIR/mask.png"

# 1. Aerial auto-detection, preflight & temp-dir auto-output
echo "[1/6] Testing Aerial auto-detection, preflight & temp-dir auto-output..."
run_ig \
  "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  "HTTP_PROXY=http://127.0.0.1:$CLOSED_PORT" \
  "HTTPS_PROXY=http://127.0.0.1:$CLOSED_PORT" \
  -- preflight
assert_eq "$IG_CODE" "0" "aerial preflight exit" "$IG_ERR"
assert_eq "$(get_kv "$IG_OUT" PROVIDER)" "aerial" "aerial preflight PROVIDER"
assert_eq "$(get_kv "$IG_OUT" PROVIDER_STATUS)" "READY" "aerial preflight PROVIDER_STATUS"
assert_eq "$(get_kv "$IG_OUT" DEFAULT_GENERATION_MODEL)" "gpt-image-2.5-flare" "aerial DEFAULT_GENERATION_MODEL"
assert_not_contains "$IG_OUT $IG_ERR" "$SECRET_AERIAL_KEY" "no key leak on preflight"

# A missing value must not turn an option into a prompt or a file name.
for flag in --prompt --out --model --prompt-file -i; do
  run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- generate "$flag" --force
  assert_eq "$IG_CODE" "1" "missing value for $flag" "$IG_ERR"
  [[ "$IG_ERR" == *"requires a value"* ]] || { echo "Wrong diagnostic: $IG_ERR" >&2; exit 1; }
done
for arg in --prompt= --force=typo --out=; do
  run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- generate --prompt test "$arg"
  assert_eq "$IG_CODE" "1" "malformed option $arg" "$IG_ERR"
done
run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- generate --prompt test -- --force
assert_eq "$IG_CODE" "1" "trailing arguments are not silently discarded" "$IG_ERR"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --prompt=--force
assert_eq "$IG_CODE" "0" "explicit option-like prompt" "$IG_ERR"
assert_eq "$(cat "$STATE_DIR/last_prompt.txt")" "--force" "literal prompt reached the provider"

run_ig \
  "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --prompt "Sticker icon" --size 1536x1536 --background transparent --output-format webp --n 1 --output-compression 90 --timeout 30
assert_eq "$IG_CODE" "0" "aerial generate auto-out exit" "$IG_ERR"
assert_eq "$(get_kv "$IG_OUT" STATUS)" "OK" "aerial generate STATUS"
assert_eq "$(get_kv "$IG_OUT" MODEL)" "gpt-image-2.5-flare" "aerial generate MODEL"
assert_eq "$(get_kv "$IG_OUT" OUTPUT_FORMAT)" "webp" "aerial generate OUTPUT_FORMAT"
AUTO_FILE="$(get_kv "$IG_OUT" OUTPUT_FILES)"
[[ -n "$AUTO_FILE" ]] || { echo "Expected non-empty OUTPUT_FILES" >&2; exit 1; }
node -e 'const fs=require("node:fs"); if(!fs.existsSync(process.argv[1])) process.exit(1);' "$AUTO_FILE"

for invalid in '--n=1.9' '--n=2x' '--output-compression=80%' '--timeout=30ms' '--timeout=2147484'; do
  run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- generate --prompt "Invalid" --output-format webp "$invalid"
  assert_eq "$IG_CODE" "1" "reject $invalid before provider selection" "$IG_ERR"
done

# 2. Overwrite safety (--out existing fails exit 1 without --force, succeeds with --force)
echo "[2/6] Testing explicit --out overwrite protection & --force..."
EXPLICIT_OUT="$NODE_TEMP_BASE/explicit/hero.png"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Hero 1" --out "$EXPLICIT_OUT"
assert_eq "$IG_CODE" "0" "explicit write #1" "$IG_ERR"

run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Hero 2" --out "$EXPLICIT_OUT"
assert_eq "$IG_CODE" "1" "explicit overwrite without --force must exit 1"

run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Hero 3" --out "$EXPLICIT_OUT" --force
assert_eq "$IG_CODE" "0" "explicit overwrite with --force succeeds" "$IG_ERR"

printf 'keep' > "$TEMP_BASE/explicit/hero-2.png"
printf 'extra\n' > "$STATE_DIR/mode.txt"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "One hero" --out "$EXPLICIT_OUT" --force
assert_eq "$IG_CODE" "0" "extra upstream images ignored" "$IG_ERR"
assert_eq "$(get_kv "$IG_OUT" IMAGE_COUNT)" "1" "one requested result"
assert_eq "$(cat "$TEMP_BASE/explicit/hero-2.png")" "keep" "untouched sibling"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Pair" --n 2 --out "$NODE_TEMP_BASE/pair.png"
assert_eq "$IG_CODE" "0" "exact count" "$IG_ERR"
[[ -f "$TEMP_BASE/pair-1.png" && -f "$TEMP_BASE/pair-2.png" ]] || { echo "Pair missing" >&2; exit 1; }
printf 'normal\n' > "$STATE_DIR/mode.txt"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Short" --n 2 --out "$NODE_TEMP_BASE/short.png"
assert_eq "$IG_CODE" "5" "reject incomplete response"
[[ ! -f "$TEMP_BASE/short-1.png" ]] || { echo "Partial response written" >&2; exit 1; }

# 3. Aerial multipart edit (single image + mask, and multi-image image[] -> 400 fallback -> image)
echo "[3/6] Testing Aerial multipart edit (single, multi-image fallback, and mask)..."
run_ig \
  "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- edit --image "$IMG1_ARG" --mask "$MASK_ARG" --prompt "Inpaint mask"
assert_eq "$IG_CODE" "0" "aerial single edit exit" "$IG_ERR"
assert_eq "$(cat "$STATE_DIR/edit_single_count.txt")" "1" "single edit field count"
assert_eq "$(cat "$STATE_DIR/edit_has_mask.txt")" "true" "single edit mask uploaded"

for kind in rgb gray_alpha transparent_rgb; do
  case "$kind" in
    rgb) data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC'; expected=1 ;;
    gray_alpha) data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR4nGNgYAAAAAMAAbitOmMAAAAASUVORK5CYII='; expected=0 ;;
    transparent_rgb) data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAABnRSTlMAAAAAAABupgeRAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC'; expected=0 ;;
  esac
  node -e 'require("node:fs").writeFileSync(process.argv[1],Buffer.from(process.argv[2],"base64"))' "$MASK_ARG" "$data"
  run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
    -- edit --image "$IMG1_ARG" --mask "$MASK_ARG" --prompt "Use this mask"
  assert_eq "$IG_CODE" "$expected" "$kind mask validation" "$IG_ERR"
done

run_ig \
  "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- edit --image "$IMG1_ARG" --image "$IMG2_ARG" --prompt "Combine two images"
assert_eq "$IG_CODE" "0" "aerial multi-image fallback edit exit" "$IG_ERR"
[[ -f "$STATE_DIR/saw_bracket.txt" ]] || { echo "Expected image[] attempt before fallback" >&2; exit 1; }
assert_eq "$(cat "$STATE_DIR/edit_single_count.txt")" "2" "fallback sent 2 image fields"

# Wrong subcommands must fail before even contacting the provider.
run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- generate --image "$IMG1_ARG" --prompt "Use this reference"
assert_eq "$IG_CODE" "1" "generate rejects ignored reference"
[[ "$IG_ERR" == *"edit"* ]] || { echo "Missing guidance for reference images" >&2; exit 1; }
run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- generate --mask "$MASK_ARG" --prompt "Use mask"
assert_eq "$IG_CODE" "1" "generate rejects ignored mask"
run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- edit --prompt "No input"
assert_eq "$IG_CODE" "1" "edit needs an input"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- edit --image ",," --prompt "No paths"
assert_eq "$IG_CODE" "1" "empty path list rejected"

# 4. OpenAI-compatible provider (auto fallback when Aerial closed: b64_json & url download)
echo "[4/6] Testing OpenAI-compatible provider (auto fallback, b64_json & url download)..."
run_ig \
  "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" \
  "OPENAI_API_KEY=$SECRET_OPENAI_KEY" \
  "OPENAI_BASE_URL=$MOCK_ORIGIN" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --prompt "OpenAI b64" --model gpt-image-1
assert_eq "$IG_CODE" "0" "openai auto-fallback b64 exit" "$IG_ERR"
assert_eq "$(get_kv "$IG_OUT" PROVIDER)" "openai-compatible" "openai auto-detected"

printf 'openai_url\n' > "$STATE_DIR/mode.txt"
run_ig \
  "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" \
  "OPENAI_API_KEY=$SECRET_OPENAI_KEY" \
  "OPENAI_BASE_URL=$MOCK_ORIGIN" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --provider openai-compatible --prompt "OpenAI URL" --model gpt-image-1
printf 'normal\n' > "$STATE_DIR/mode.txt"
assert_eq "$IG_CODE" "0" "openai url download exit" "$IG_ERR"
URL_FILE="$(get_kv "$IG_OUT" OUTPUT_FILES)"
node -e 'const fs=require("node:fs"); if(!fs.existsSync(process.argv[1])) process.exit(1);' "$URL_FILE"

# 5. Gemini provider (auto fallback via GEMINI_API_KEY + GEMINI_BASE_URL: generate & edit)
echo "[5/6] Testing Gemini provider (auto fallback, generateContent inlineData generate & edit)..."
run_ig \
  "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" \
  "GEMINI_API_KEY=$SECRET_GEMINI_KEY" \
  "GEMINI_BASE_URL=$MOCK_ORIGIN" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --prompt "Gemini art"
assert_eq "$IG_CODE" "0" "gemini auto-fallback generate exit" "$IG_ERR"
assert_eq "$(get_kv "$IG_OUT" PROVIDER)" "gemini" "gemini auto-detected"
printf 'extra\n' > "$STATE_DIR/mode.txt"
run_ig "GEMINI_API_KEY=$SECRET_GEMINI_KEY" "GEMINI_BASE_URL=$MOCK_ORIGIN" "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --provider gemini --prompt "One result"
printf 'normal\n' > "$STATE_DIR/mode.txt"
assert_eq "$(get_kv "$IG_OUT" IMAGE_COUNT)" "1" "gemini caps extra inline parts" "$IG_ERR"
assert_eq "$(cat "$STATE_DIR/gemini_inline_count.txt")" "0" "gemini generate inlineCount=0"

run_ig \
  "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" \
  "GEMINI_API_KEY=$SECRET_GEMINI_KEY" \
  "GEMINI_BASE_URL=$MOCK_ORIGIN" \
  "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- edit --provider gemini --image "$IMG1_ARG" --prompt "Gemini edit"
assert_eq "$IG_CODE" "0" "gemini edit exit" "$IG_ERR"
assert_eq "$(cat "$STATE_DIR/gemini_inline_count.txt")" "1" "gemini edit inlineCount=1"

# 6. Guardrails, Error Exit Codes (1, 2, 3, 4, 5) & Secret Redaction
echo "[6/6] Testing guardrails, exit codes (1/2/3/4/5) & stderr secret redaction..."

# 6a. transparent + jpeg -> exit 1
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Bad combo" --background transparent --output-format jpeg
assert_eq "$IG_CODE" "1" "transparent + jpeg rejected with exit 1"

# 6b. Unreachable Aerial with no fallback keys -> exit 2
run_ig "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" -- preflight
assert_eq "$IG_CODE" "2" "unreachable with no fallback keys exits with 2"

for provider in openai-compatible gemini; do
  run_ig "IMAGEGEN_API_KEY=$SECRET_OPENAI_KEY" -- preflight --provider "$provider" --base-url "http://127.0.0.1:$CLOSED_PORT"
  assert_eq "$IG_CODE" "2" "$provider unreachable" "$IG_ERR"
  assert_not_contains "$IG_OUT" "READY" "no false readiness"
  for mode in catalog_down catalog_bad catalog_empty; do
    echo "$mode" > "$STATE_DIR/mode.txt"
    run_ig "IMAGEGEN_API_KEY=$SECRET_OPENAI_KEY" -- preflight --provider "$provider" --base-url "$MOCK_ORIGIN"
    expected=5
    if [[ "$mode" == catalog_empty ]]; then expected=3; fi
    assert_eq "$IG_CODE" "$expected" "$provider $mode" "$IG_ERR"
    assert_not_contains "$IG_OUT" "READY" "catalog check failed"
  done
done
printf 'normal\n' > "$STATE_DIR/mode.txt"

echo generation_only > "$STATE_DIR/mode.txt"
for provider in aerial openai-compatible gemini; do
  opts=(--provider "$provider" --base-url "$MOCK_ORIGIN")
  run_ig "IMAGEGEN_API_KEY=$SECRET_OPENAI_KEY" -- preflight "${opts[@]}"
  assert_eq "$IG_CODE" "0" "$provider generation-only catalog" "$IG_ERR"
  assert_eq "$(get_kv "$IG_OUT" DEFAULT_EDIT_MODEL)" "" "$provider has no edit default"
  assert_eq "$(get_kv "$IG_OUT" IMAGE_EDIT_MODELS)" "" "$provider has no edit models"
  run_ig "IMAGEGEN_API_KEY=$SECRET_OPENAI_KEY" "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
    -- edit "${opts[@]}" --image "$IMG1_ARG" --prompt test
  assert_eq "$IG_CODE" "3" "$provider has no edit route" "$IG_ERR"
done
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- preflight --model unknown
assert_eq "$IG_CODE" "3" "Aerial unknown model" "$IG_ERR"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- edit --image "$IMG1_ARG" --prompt test --model dall-e-3
assert_eq "$IG_CODE" "3" "explicit model cannot enable a missing Aerial edit route" "$IG_ERR"
run_ig "IMAGEGEN_API_KEY=$SECRET_GEMINI_KEY" "IMAGEGEN_OUT_DIR=$NODE_AUTO_OUT_DIR" \
  -- generate --provider gemini --base-url "$MOCK_ORIGIN" --prompt test
assert_eq "$IG_CODE" "0" "Gemini selects the catalog generation model" "$IG_ERR"
assert_eq "$(get_kv "$IG_OUT" MODEL)" "imagen-4.0-generate-001" "Gemini predict model"

# 6c. Auth 401 -> exit 3 & key scrubbed
printf 'auth_401\n' > "$STATE_DIR/mode.txt"
run_ig \
  "AERIAL_CONFIG_DIR=$NODE_CLOSED_CFG_DIR" \
  "OPENAI_API_KEY=$SECRET_OPENAI_KEY" \
  "OPENAI_BASE_URL=$MOCK_ORIGIN" \
  -- generate --prompt "Auth fail" --model gpt-image-1
assert_eq "$IG_CODE" "3" "OpenAI 401 exits with 3"
assert_not_contains "$IG_ERR" "$SECRET_OPENAI_KEY" "OpenAI key scrubbed from stderr"

# 6d. Content-policy 400 -> exit 4 & key scrubbed
printf 'policy_400\n' > "$STATE_DIR/mode.txt"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Blocked"
assert_eq "$IG_CODE" "4" "Content-policy 400 exits with 4"
assert_not_contains "$IG_ERR" "$SECRET_AERIAL_KEY" "Aerial key scrubbed from stderr"

# 6e. Corrupt non-image bytes -> exit 5
printf 'corrupt_bytes\n' > "$STATE_DIR/mode.txt"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Corrupt"
assert_eq "$IG_CODE" "5" "Corrupt non-image bytes rejected with exit 5"
printf 'normal\n' > "$STATE_DIR/mode.txt"

printf 'bad_batch\n' > "$STATE_DIR/mode.txt"
printf 'original' > "$TEMP_BASE/batch-1.png"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Batch" --n 2 --out "$NODE_TEMP_BASE/batch.png" --force
assert_eq "$IG_CODE" "5" "reject corrupt second result"
assert_eq "$(cat "$TEMP_BASE/batch-1.png")" "original" "first destination preserved"
printf 'normal\n' > "$STATE_DIR/mode.txt"
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" -- generate --prompt "Wrong format" --out "$NODE_TEMP_BASE/result.jpg"
assert_eq "$IG_CODE" "5" "reject PNG at JPEG path"
[[ ! -e "$TEMP_BASE/result.jpg" ]] || { echo "Incorrect format saved" >&2; exit 1; }

# An explicit format also constrains files whose names are generated by the CLI.
run_ig "AERIAL_CONFIG_DIR=$NODE_AERIAL_CFG_DIR" "IMAGEGEN_OUT_DIR=$NODE_TEMP_BASE/wrong-auto" \
  -- generate --prompt "Wrong JPEG" --output-format jpg
assert_eq "$IG_CODE" "5" "reject PNG when JPEG requested with automatic name" "$IG_ERR"
[[ ! -e "$TEMP_BASE/wrong-auto" ]] || { echo "Wrong-format output created" >&2; exit 1; }
mkdir "$TEMP_BASE/wrong-dir"
run_ig "GEMINI_API_KEY=$SECRET_GEMINI_KEY" "GEMINI_BASE_URL=$MOCK_ORIGIN" \
  -- generate --provider gemini --prompt "Wrong WebP" --output-format webp --out "$NODE_TEMP_BASE/wrong-dir"
assert_eq "$IG_CODE" "5" "reject Gemini PNG in a WebP output directory" "$IG_ERR"
[[ -z "$(ls -A "$TEMP_BASE/wrong-dir")" ]] || { echo "Wrong-format file saved" >&2; exit 1; }

echo "ALL Bash imagegen tests passed!"
