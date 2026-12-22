---
name: imagegen
description: >-
  Generate new raster images and edit, restyle, combine, or inpaint existing images
  (including transparent-background PNG/WebP stickers, icons, logos, UI mockups, hero
  banners, multi-image reference edits, and alpha masks) across local Aerial proxy,
  OpenAI-compatible Images gateways, or Google Gemini. Use whenever the user asks to
  create, generate, edit, modify, restyle, or composite images or visual assets.
---

# Multi-Provider Image Generation & Editing (`imagegen`)

Generate and edit verified raster images (`png`, `webp`, `jpeg`) through a unified cross-platform CLI supporting **local Aerial** (`@jiayunxie/aerial`), **OpenAI-compatible Images APIs** (OpenAI, LiteLLM, OpenRouter, NewAPI, custom gateways), and **Google Gemini** (`gemini-2.5-flash-image`, `gemini-3-pro-image-preview`, `imagen-*`).

## Invariants

1. **Zero secret exposure**: Never print, echo, or commit API keys (`IMAGEGEN_API_KEY`, `AERIAL_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `GOOGLE_API_KEY`, or `<AERIAL_CONFIG_DIR>/api_key`). Let the helper scripts resolve keys silently and scrub secrets from `stderr`.
2. **Never hardcode `gpt-image-1` on Aerial**: Aerial does not remap OpenAI aliases. Let `imagegen` auto-discover the catalog model from `GET /v1/models` (`aerial.routes` containing `image_generation` / `image_edit`, e.g. `gpt-image-2.5-flare`) unless the user explicitly specifies a catalog-supported model.
3. **Safe file writes & temp defaults**:
   - When `-Out` / `--out` is omitted, images are saved automatically to `<os.tmpdir()>/imagegen/imagegen-<YYYYMMDD-HHmmss>-<rand4>.<ext>` (or `$IMAGEGEN_OUT_DIR`).
   - When `-Out` / `--out` targets an explicit file path, exclusive write (`wx`) is enforced—never overwrite an existing file unless `-Force` / `--force` is passed intentionally.
   - Only the requested number of images may be saved. Excess results are ignored and short batches fail before writing files, even with `--force`.
4. **Quota & retry discipline**: Image calls consume provider quota and can take 10–120s. Keep default timeout (`300s`), never blind-retry exit `4` (content-policy/safety blocks), and inspect `stderr` before retrying.

## Provider Auto-Detection (`auto`)

When `-Provider` / `--provider` is omitted or `auto`, `imagegen` resolves the active backend in order:

1. `$IMAGEGEN_PROVIDER` (`aerial` | `openai-compatible` | `gemini`) if set.
2. Explicit `-BaseUrl` / `--base-url` or `$IMAGEGEN_BASE_URL`:
   - Responds to `GET /health` with `{"service":"aerial"}` -> `aerial`.
   - Hostname contains `generativelanguage.googleapis.com` -> `gemini`.
   - Otherwise -> `openai-compatible`.
3. Local Aerial quick loopback probe (`GET <aerialOrigin>/health`, bypassing `HTTP_PROXY`/`HTTPS_PROXY`) -> `aerial` if healthy.
4. `$OPENAI_API_KEY` or `$OPENAI_BASE_URL` configured -> `openai-compatible` (default base `https://api.openai.com/v1`).
5. `$GEMINI_API_KEY` or `$GOOGLE_API_KEY` configured -> `gemini` (default base `https://generativelanguage.googleapis.com/v1beta`).
6. Otherwise fails fast with exit `2` and setup instructions.

## Helper Scripts

Resolve relative to this `SKILL.md`:
- **Windows / PowerShell**: [imagegen.ps1](./scripts/imagegen.ps1) — `pwsh -NoProfile -ExecutionPolicy Bypass -File "<script>" ...` (or `powershell`).
- **macOS / Linux / Git Bash**: [imagegen.sh](./scripts/imagegen.sh) — `bash "<script>" ...`.

Supply a value for every option except help and force. In Bash or Node use `--prompt=--force`
to pass a literal flag as text. A separate `--force` after a missing value is an error.

Subcommands (`IG` = script invocation above; `stdout` emits deterministic `KEY=VALUE` lines, `stderr` emits `ERROR:` / `WARNING:`):

- `preflight`:
  - PowerShell: `IG preflight [-Provider <auto|aerial|openai-compatible|gemini>] [-BaseUrl "<url>"] [-ConfigDir "<dir>"]`
  - Bash: `IG preflight [--provider <auto|aerial|openai-compatible|gemini>] [--base-url "<url>"] [--config-dir "<dir>"]`
  - Outputs `PROVIDER`, `PROVIDER_STATUS=READY`, `ENDPOINT_BASE`, `AUTH_PRESENT`, `AVAILABLE_PROVIDERS`, `IMAGE_GENERATION_MODELS`, `IMAGE_EDIT_MODELS`, `DEFAULT_GENERATION_MODEL`, `DEFAULT_EDIT_MODEL`.
  - Readiness requires a reachable, well-formed model catalog. An empty default means the selected model or catalog lacks that operation. Aerial requires a listed model with the requested route.
  - OpenAI-compatible and Gemini gateways can omit models. Specify `--model` to skip catalog discovery on a direct call. Without an override, the CLI uses the same selection as preflight, preferring `gemini-2.5-flash-image` when available. Imagen and DALL·E 3 only support generation.
- `generate`:
  - PowerShell: `IG generate -Prompt "<text>" [-PromptFile "<file>"] [-Out "<path>"] [-Provider <p>] [-Model "<id>"] [-Size "<WxH|auto>"] [-Quality <low|medium|high|auto>] [-Background <transparent|opaque|auto>] [-OutputFormat <png|webp|jpeg>] [-OutputCompression <1..100>] [-N <1..10>] [-BaseUrl "<url>"] [-TimeoutSeconds 300] [-Force]`
  - Bash: `IG generate --prompt "<text>" [--prompt-file "<file>"] [--out "<path>"] [--provider <p>] [--model "<id>"] [--size "<WxH|auto>"] [--quality <low|medium|high|auto>] [--background <transparent|opaque|auto>] [--output-format <png|webp|jpeg>] [--output-compression <1..100>] [--n <1..10>] [--base-url "<url>"] [--timeout 300] [--force]`
- `edit`:
  - Use this subcommand for reference images and masks. Passing them to `generate` or `preflight` returns exit code 1 before provider selection.
  - PowerShell: `IG edit -Image "<img1>"[,"<img2>"] [-Mask "<mask.png>"] -Prompt "<text>" [-PromptFile "<file>"] [-Out "<path>"] [-Provider <p>] [-Model "<id>"] [-Size "<WxH|auto>"] [-Quality <low|medium|high|auto>] [-Background <transparent|opaque|auto>] [-OutputFormat <png|webp|jpeg>] [-OutputCompression <1..100>] [-N <1..10>] [-BaseUrl "<url>"] [-TimeoutSeconds 300] [-Force]`
  - Bash: `IG edit --image "<img1>" [--image "<img2>"] [--mask "<mask.png>"] --prompt "<text>" [--prompt-file "<file>"] [--out "<path>"] [--provider <p>] [--model "<id>"] [--size "<WxH|auto>"] [--quality <low|medium|high|auto>] [--background <transparent|opaque|auto>] [--output-format <png|webp|jpeg>] [--output-compression <1..100>] [--n <1..10>] [--base-url "<url>"] [--timeout 300] [--force]`

**Output `KEY=VALUE` fields (`generate` / `edit`)**: `STATUS=OK`, `PROVIDER`, `ACTION`, `ENDPOINT_BASE`, `MODEL`, `OUTPUT_FORMAT`, `IMAGE_COUNT`, `OUTPUT_FILES` (`;`-separated paths when `n > 1`), `BYTES_WRITTEN`, `ELAPSED_MS`.

**Exit codes**:
- `0`: Success (`PROVIDER_STATUS=READY` or verified image(s) written to disk).
- `1`: CLI / local validation error (missing prompt/image, output file exists without `--force`, `transparent` + `jpeg` mismatch, invalid size `> 8,294,400` px on `gpt-image-2.5-*`, upload `> 30 MiB` raw / `32 MiB` body).
- `2`: No provider reachable/configured or local Aerial port conflict.
- `3`: Authentication, `login_required`, or model catalog entitlement error.
- `4`: Content-policy / safety / moderation block (do **not** blind-retry; revise prompt or input image).
- `5`: Upstream `429`, `5xx`, network timeout, corrupt response bytes, or an image format that conflicts with the destination extension or explicit `--output-format`. The script validates the whole batch before writing. With automatic names and no format specified, the extension follows the response bytes.

---

## Workflow

### 1. Run `preflight` Once per Session
Verify active provider and model defaults before generating or editing:
- **Exit `0` (`PROVIDER_STATUS=READY`)**: Inspect `PROVIDER` and `DEFAULT_GENERATION_MODEL` / `DEFAULT_EDIT_MODEL`.
- **Exit `2`**: Start local Aerial (`aerial service start` on Windows/macOS, `aerial start` on Linux) or ask the user to configure `OPENAI_API_KEY`, `GEMINI_API_KEY`, or `IMAGEGEN_BASE_URL` + `IMAGEGEN_API_KEY`.
- **Exit `3`**: On Aerial, ask the user to run `aerial login` (or `aerial probe`); on OpenAI/Gemini, verify the API key and model permissions.

### 2. Choose Parameters Intentionally
- **Output Path**:
  - Pass `-Out "<project-asset-path>"` when creating or updating a specific repo file (add `-Force` / `--force` only when intentionally replacing an existing file).
  - Omit `-Out` / `--out` for scratch previews or ad-hoc generations; read the resulting path from `OUTPUT_FILES`.
- **Transparency & Format**:
  - Icons, stickers, sprites, logos, UI overlays -> `-Background transparent -OutputFormat png` (or `webp`). Never pair `transparent` with `jpeg`.
  - Hero banners, photos, full-bleed cards -> `-Background opaque` with `png`, `webp`, or `jpeg`.
- **Sizes**:
  - Square: `1024x1024` (standard) or `1536x1536` (HD square on `gpt-image-2.5-*` — never `2048x2048` or `4096x4096`, which exceed `8,294,400` px).
  - Landscape / Widescreen: `1536x1024` or 4K `3840x2160` (`gpt-image-2.5-flare`).
  - Portrait: `1024x1536`.
- **Complex Prompts**: Use `-PromptFile` / `--prompt-file` for multi-line or quote-heavy prompts to avoid shell escaping issues.

### 3. Generate / Edit & Visually Verify
1. Run `generate` or `edit` (keep total input images + optional PNG `-Mask` under **30 MiB**).
   A mask needs a PNG alpha channel or a `tRNS` transparency entry. The CLI checks that metadata before uploading.
2. Read `OUTPUT_FILES` and `BYTES_WRITTEN` from `stdout`.
3. In multimodal agent environments, inspect the saved image file (e.g., `read_file` on `OUTPUT_FILES`) to verify composition, text accuracy, and alpha transparency before finishing.
