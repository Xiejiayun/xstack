<#
.SYNOPSIS
    End-to-end offline integration test suite for skills/imagegen/scripts/imagegen.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$igScript = Join-Path $repoRoot 'skills/imagegen/scripts/imagegen.ps1'
$pwshExe = (Get-Process -Id $PID).Path

if (-not (Test-Path -LiteralPath $igScript -PathType Leaf)) {
    throw "Script under test not found: $igScript"
}

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if (-not $nodeCmd) {
    throw "Node.js ('node') is required to run the mock HTTP server for imagegen tests."
}

$tempBase = Join-Path ([System.IO.Path]::GetTempPath()) ("imagegen-ps1-test-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempBase -Force | Out-Null

function Assert-Eq([string]$Actual, [string]$Expected, [string]$Label, [string]$Diag = '') {
    if ($Actual -ne $Expected) {
        $extra = if ([string]::IsNullOrWhiteSpace($Diag)) { '' } else { "`nDiagnostics:`n$Diag" }
        throw "Assertion failed [$Label]: expected '$Expected', got '$Actual'$extra"
    }
}

function Assert-Match([string]$Actual, [string]$Pattern, [string]$Label, [string]$Diag = '') {
    if ($Actual -notmatch $Pattern) {
        $extra = if ([string]::IsNullOrWhiteSpace($Diag)) { '' } else { "`nDiagnostics:`n$Diag" }
        throw "Assertion failed [$Label]: expected match '$Pattern', got '$Actual'$extra"
    }
}

function Assert-NotContains([string]$Haystack, [string]$Needle, [string]$Label) {
    if ($Haystack.IndexOf($Needle, [System.StringComparison]::Ordinal) -ge 0) {
        throw "Assertion failed [$Label]: secret or forbidden substring leaked in output!"
    }
}

function Parse-Kv([string[]]$Lines) {
    $map = @{}
    foreach ($line in @($Lines)) {
        if ($line -match '^([A-Z0-9_]+)=(.*)$') {
            $map[$Matches[1]] = $Matches[2]
        }
    }
    return $map
}

$heritableEnvNames = @(
    'IMAGEGEN_PROVIDER',
    'IMAGEGEN_BASE_URL',
    'IMAGEGEN_API_KEY',
    'IMAGEGEN_MODEL',
    'IMAGEGEN_OUT_DIR',
    'AERIAL_CONFIG_DIR',
    'AERIAL_BASE_URL',
    'AERIAL_API_KEY',
    'OPENAI_BASE_URL',
    'OPENAI_API_KEY',
    'GEMINI_BASE_URL',
    'GEMINI_API_KEY',
    'GOOGLE_API_KEY',
    'HTTP_PROXY',
    'HTTPS_PROXY',
    'http_proxy',
    'https_proxy'
)

function Run-Ig([hashtable]$EnvOverrides, [string[]]$ScriptArgs) {
    $savedEnv = @{}
    foreach ($k in $heritableEnvNames) {
        $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
    }
    foreach ($entry in $EnvOverrides.GetEnumerator()) {
        [System.Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $igScript @ScriptArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
        foreach ($k in $heritableEnvNames) {
            [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
        }
    }

    $stdout = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stderr = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$($_.Exception.Message)" })
    return [PSCustomObject]@{
        ExitCode = $code
        Lines    = $stdout
        Stdout   = ($stdout -join "`n")
        Stderr   = ($stderr -join "`n")
        Kv       = (Parse-Kv $stdout)
    }
}

$mockProc = $null
try {
    # Prepare minimal valid PNG & WebP fixtures
    $validPngB64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
    $validPngBytes = [Convert]::FromBase64String($validPngB64)
    # Minimal valid RIFF....WEBP header + VP8L chunk
    $validWebpBytes = [byte[]](
        0x52, 0x49, 0x46, 0x46, 0x1A, 0x00, 0x00, 0x00,
        0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4C,
        0x0D, 0x00, 0x00, 0x00, 0x2F, 0x00, 0x00, 0x00,
        0x10, 0x07, 0x10, 0x11, 0x11, 0x88, 0x88, 0xFE,
        0x07, 0x00
    )
    $validWebpB64 = [Convert]::ToBase64String($validWebpBytes)

    $fixturesDir = Join-Path $tempBase 'fixtures'
    $aerialCfgDir = Join-Path $tempBase 'aerial-cfg'
    $autoOutDir = Join-Path $tempBase 'auto-out'
    $stateDir = Join-Path $tempBase 'state'
    New-Item -ItemType Directory -Path $fixturesDir -Force | Out-Null
    New-Item -ItemType Directory -Path $aerialCfgDir -Force | Out-Null
    New-Item -ItemType Directory -Path $autoOutDir -Force | Out-Null
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null

    $img1Path = Join-Path $fixturesDir 'input1.png'
    $img2Path = Join-Path $fixturesDir 'input2.png'
    $maskPath = Join-Path $fixturesDir 'mask.png'
    [System.IO.File]::WriteAllBytes($img1Path, $validPngBytes)
    [System.IO.File]::WriteAllBytes($img2Path, $validPngBytes)
    [System.IO.File]::WriteAllBytes($maskPath, $validPngBytes)

    $secretAerialKey = 'sk-aerial-secret-99887766'
    $secretOpenAiKey = 'sk-openai-secret-55443322'
    $secretGeminiKey = 'AIzaSyMockGeminiSecret11223344'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $aerialCfgDir 'api_key'), "$secretAerialKey`n", $utf8NoBom)

    # Both integration suites use the same two-port readiness protocol.
    $mockServerMjs = Join-Path $tempBase 'mock-server.mjs'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'imagegen-listener.mjs') -Destination $tempBase
    $mockServerCode = @'
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { startImageMock } from "./imagegen-listener.mjs";

const stateDir = process.env.MOCK_STATE_DIR;
const pngB64 = process.env.MOCK_PNG_B64;
const webpB64 = process.env.MOCK_WEBP_B64;
const pngBytes = Buffer.from(pngB64, "base64");

function readMode() {
  const p = path.join(stateDir, "mode.txt");
  return fs.existsSync(p) ? fs.readFileSync(p, "utf8").trim() : "normal";
}

function logReq(entry) {
  fs.appendFileSync(path.join(stateDir, "requests.jsonl"), JSON.stringify(entry) + "\n");
}

function collectBody(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => resolve(Buffer.concat(chunks)));
  });
}

// Server 1: Unified multi-provider mock server
const server = http.createServer(async (req, res) => {
  const bodyBuf = await collectBody(req);
  const bodyStr = bodyBuf.toString("latin1");
  const mode = readMode();
  const u = new URL(req.url, `http://${req.headers.host}`);

  logReq({
    method: req.method,
    pathname: u.pathname,
    auth: req.headers["authorization"] || "",
    googKey: req.headers["x-goog-api-key"] || "",
    contentType: req.headers["content-type"] || "",
    mode,
  });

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

  // 1. Aerial /health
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

  // 2. Aerial & OpenAI-compatible /v1/models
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
          id: "gpt-4o-mini",
          aerial: { supported: true, routes: ["chat_completions"] },
        },
        {
          id: "gpt-image-2.5-flare",
          aerial: { supported: true, routes: ["image_generation", "image_edit"] },
          supported_endpoints: ["/v1/images/generations", "/v1/images/edits"],
        },
      ],
    }));
    return;
  }

  // 3. Static asset download for OpenAI url fallback
  if (req.method === "GET" && u.pathname === "/assets/generated.png") {
    res.writeHead(200, { "Content-Type": "image/png" });
    res.end(pngBytes);
    return;
  }

  // 4. POST /v1/images/generations (Aerial & OpenAI-compatible)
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
    fs.writeFileSync(path.join(stateDir, "last_gen.json"), JSON.stringify(parsed));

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
      usage: { total_tokens: 120 },
      data: Array.from({ length: mode === "extra" ? 2 : 1 }, () => ({ b64_json: outFmt })),
    }));
    return;
  }

  // 5. POST /v1/images/edits (Multipart single image, image[] -> 400 fallback -> image, optional mask)
  if (req.method === "POST" && u.pathname === "/v1/images/edits") {
    const hasBracketField = bodyStr.includes('name="image[]"');
    const singleMatches = bodyStr.match(/name="image"/g) || [];
    const hasMask = bodyStr.includes('name="mask"');

    if (hasBracketField) {
      fs.writeFileSync(path.join(stateDir, "saw_bracket_attempt.txt"), "true");
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: { code: "invalid_field", message: "Unexpected field image[]; use image instead." },
      }));
      return;
    }

    fs.writeFileSync(
      path.join(stateDir, "last_edit.json"),
      JSON.stringify({
        singleFieldCount: singleMatches.length,
        hasMask,
        hasModelFlare: bodyStr.includes("gpt-image-2.5-flare"),
      })
    );

    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({
      data: [{ b64_json: pngB64 }],
    }));
    return;
  }

  // 6. Gemini GET /v1beta/models
  if (req.method === "GET" && u.pathname === "/v1beta/models") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({
      models: [{ name: "models/gemini-2.5-flash-image" }],
    }));
    return;
  }

  // 7. Gemini POST /v1beta/models/<model>:generateContent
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
    fs.writeFileSync(
      path.join(stateDir, "last_gemini.json"),
      JSON.stringify({
        pathname: u.pathname,
        inlineCount,
        modalities: parsed?.generationConfig?.responseModalities || [],
        aspectRatio: parsed?.generationConfig?.imageConfig?.aspectRatio || "",
      })
    );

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
            parts: [
              { text: "Generated image" },
              ...Array.from({ length: mode === "extra" ? 2 : 1 }, () => ({ inlineData: { mimeType: "image/png", data: pngB64 } })),
            ],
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
'@
    [System.IO.File]::WriteAllText($mockServerMjs, $mockServerCode, $utf8NoBom)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $nodeCmd.Source
    $psi.Arguments = "`"$mockServerMjs`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['MOCK_STATE_DIR'] = $stateDir
    $psi.EnvironmentVariables['MOCK_PNG_B64'] = $validPngB64
    $psi.EnvironmentVariables['MOCK_WEBP_B64'] = $validWebpB64

    $mockProc = [System.Diagnostics.Process]::Start($psi)

    $portsFile = Join-Path $stateDir 'ports.txt'
    $startup = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $portsFile)) {
        if ($mockProc.HasExited) {
            throw "Mock server exited before startup with code $($mockProc.ExitCode)"
        }
        if ($startup.Elapsed.TotalSeconds -ge 60) {
            throw "Mock server did not start within 60 seconds"
        }
        Start-Sleep -Milliseconds 100
    }

    $ports = [IO.File]::ReadAllText($portsFile).Trim()
    if ($ports -notmatch '^(\d+) (\d+)$' -or $Matches[1] -eq $Matches[2]) {
        throw "Invalid mock port information"
    }
    $mockPort = $Matches[1]
    $closedPort = $Matches[2]
    $mockOrigin = "http://127.0.0.1:$mockPort"
    $closedOrigin = "http://127.0.0.1:$closedPort"

    # Write UTF-8 without BOM so Node JSON.parse succeeds on both PowerShell 5.1 (.NET Framework) and pwsh 7+!
    [System.IO.File]::WriteAllText((Join-Path $aerialCfgDir 'config.json'), "{`"host`":`"127.0.0.1`",`"port`":$mockPort}", $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), "normal", $utf8NoBom)

    # -------------------------------------------------------------------------
    # Test 1: Aerial auto-detection preflight + proxy-bypass verification + generate (temp auto-output)
    # -------------------------------------------------------------------------
    Write-Output "[1/6] Testing Aerial auto-detection, preflight & temp-dir auto-output..."
    $aerialEnv = @{
        AERIAL_CONFIG_DIR = $aerialCfgDir
        IMAGEGEN_OUT_DIR  = $autoOutDir
        # Set bogus HTTP_PROXY to prove loopback 127.0.0.1 bypasses proxy!
        HTTP_PROXY        = "http://127.0.0.1:$closedPort"
        HTTPS_PROXY       = "http://127.0.0.1:$closedPort"
    }
    $pre = Run-Ig $aerialEnv @('preflight')
    Assert-Eq "$($pre.ExitCode)" "0" "aerial preflight exit" $pre.Stderr
    Assert-Eq $pre.Kv['PROVIDER'] 'aerial' 'aerial preflight PROVIDER'
    Assert-Eq $pre.Kv['PROVIDER_STATUS'] 'READY' 'aerial preflight PROVIDER_STATUS'
    Assert-Eq $pre.Kv['AUTH_PRESENT'] 'true' 'aerial preflight AUTH_PRESENT'
    Assert-Eq $pre.Kv['DEFAULT_GENERATION_MODEL'] 'gpt-image-2.5-flare' 'aerial preflight DEFAULT_GENERATION_MODEL'
    Assert-Eq $pre.Kv['DEFAULT_EDIT_MODEL'] 'gpt-image-2.5-flare' 'aerial preflight DEFAULT_EDIT_MODEL'
    Assert-NotContains "$($pre.Stdout)`n$($pre.Stderr)" $secretAerialKey 'aerial preflight no key leak'

    # PowerShell has already bound this as a string. Keep it literal in the Node CLI.
    $literal = Run-Ig $aerialEnv @('generate', '-Prompt:--force')
    Assert-Eq "$($literal.ExitCode)" '0' 'explicit option-like prompt' $literal.Stderr
    $literalRequest = Get-Content -LiteralPath (Join-Path $stateDir 'last_gen.json') -Raw | ConvertFrom-Json
    Assert-Eq $literalRequest.prompt '--force' 'literal prompt reached the provider'

    # Generate without -Out -> saves automatically into IMAGEGEN_OUT_DIR
    $genAuto = Run-Ig $aerialEnv @(
        'generate',
        '-Prompt', 'A crisp transparent sticker icon',
        '-Size', '1536x1536',
        '-Quality', 'high',
        '-Background', 'transparent',
        '-OutputFormat', 'webp',
        '-N', '1', '-OutputCompression', '90', '-TimeoutSeconds', '30'
    )
    Assert-Eq "$($genAuto.ExitCode)" "0" "aerial generate auto-out exit" $genAuto.Stderr
    Assert-Eq $genAuto.Kv['STATUS'] 'OK' 'aerial generate STATUS'
    Assert-Eq $genAuto.Kv['PROVIDER'] 'aerial' 'aerial generate PROVIDER'
    Assert-Eq $genAuto.Kv['MODEL'] 'gpt-image-2.5-flare' 'aerial generate auto-discovered model'
    Assert-Eq $genAuto.Kv['OUTPUT_FORMAT'] 'webp' 'aerial generate OUTPUT_FORMAT'
    $autoSavedFile = $genAuto.Kv['OUTPUT_FILES']
    Assert-Eq (Test-Path -LiteralPath $autoSavedFile -PathType Leaf).ToString() 'True' 'auto-saved temp file exists'
    if (-not $autoSavedFile.StartsWith($autoOutDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Expected auto-output file '$autoSavedFile' to reside under '$autoOutDir'"
    }
    $lastGen = Get-Content -LiteralPath (Join-Path $stateDir 'last_gen.json') -Raw | ConvertFrom-Json
    Assert-Eq $lastGen.model 'gpt-image-2.5-flare' 'sent model in JSON'
    Assert-Eq $lastGen.size '1536x1536' 'sent size in JSON'
    Assert-Eq $lastGen.background 'transparent' 'sent background in JSON'
    Assert-Eq "$($lastGen.output_compression)" '90' 'sent integer compression'
    Assert-Eq "$($lastGen.n)" '1' 'sent integer count'

    foreach ($case in @(@('-N','1.9'), @('-N','2x'), @('-OutputCompression','80%'), @('-TimeoutSeconds','30ms'), @('-TimeoutSeconds','2147484'))) {
        $invalid = Run-Ig @{ AERIAL_BASE_URL = $closedOrigin } (@('generate','-Prompt','Invalid','-OutputFormat','webp') + $case)
        Assert-Eq "$($invalid.ExitCode)" '1' "reject $case before provider selection" $invalid.Stderr
        Assert-Match $invalid.Stderr 'Expected an integer' 'numeric option diagnostic'
    }

    # -------------------------------------------------------------------------
    # Test 2: Overwrite safety (-Out existing fails exit 1 without -Force, succeeds with -Force)
    # -------------------------------------------------------------------------
    Write-Output "[2/6] Testing explicit -Out overwrite protection & -Force..."
    $explicitOut = Join-Path $tempBase 'explicit/hero.png'
    $genExplicit1 = Run-Ig $aerialEnv @('generate', '-Prompt', 'First hero', '-Out', $explicitOut)
    Assert-Eq "$($genExplicit1.ExitCode)" "0" "explicit write #1 exit" $genExplicit1.Stderr
    Assert-Eq (Test-Path -LiteralPath $explicitOut -PathType Leaf).ToString() 'True' 'explicit file created'

    $genNoForce = Run-Ig $aerialEnv @('generate', '-Prompt', 'Overwrite without force', '-Out', $explicitOut)
    Assert-Eq "$($genNoForce.ExitCode)" "1" "explicit overwrite without -Force must fail exit 1"

    $genWithForce = Run-Ig $aerialEnv @('generate', '-Prompt', 'Overwrite with force', '-Out', $explicitOut, '-Force')
    Assert-Eq "$($genWithForce.ExitCode)" "0" "explicit overwrite with -Force succeeds" $genWithForce.Stderr

    $sibling = Join-Path $tempBase 'explicit/hero-2.png'
    [IO.File]::WriteAllText($sibling, 'keep')
    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'extra', $utf8NoBom)
    $extra = Run-Ig $aerialEnv @('generate', '-Prompt', 'One hero', '-Out', $explicitOut, '-Force')
    Assert-Eq $extra.Kv['IMAGE_COUNT'] '1' 'one requested result' $extra.Stderr
    Assert-Eq ([IO.File]::ReadAllText($sibling)) 'keep' 'untouched sibling'
    $pair = Run-Ig $aerialEnv @('generate', '-Prompt', 'Pair', '-N', '2', '-Out', (Join-Path $tempBase 'pair.png'))
    Assert-Eq $pair.Kv['IMAGE_COUNT'] '2' 'exact count' $pair.Stderr
    Assert-Eq (Test-Path -LiteralPath (Join-Path $tempBase 'pair-2.png')).ToString() 'True' 'second output'
    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'normal', $utf8NoBom)
    $short = Run-Ig $aerialEnv @('generate', '-Prompt', 'Short', '-N', '2', '-Out', (Join-Path $tempBase 'short.png'))
    Assert-Eq "$($short.ExitCode)" '5' 'reject incomplete response'
    Assert-Eq (Test-Path -LiteralPath (Join-Path $tempBase 'short-1.png')).ToString() 'False' 'no partial result'

    # -------------------------------------------------------------------------
    # Test 3: Aerial multipart edit (single image, multi-image image[] -> 400 fallback -> image, PNG mask)
    # -------------------------------------------------------------------------
    Write-Output "[3/6] Testing Aerial multipart edit (single, multi-image fallback, and mask)..."
    $editSingleOut = Join-Path $tempBase 'edit-single.png'
    $ed1 = Run-Ig $aerialEnv @('edit', '-Image', $img1Path, '-Mask', $maskPath, '-Prompt', 'Inpaint center', '-Out', $editSingleOut)
    Assert-Eq "$($ed1.ExitCode)" "0" "aerial single edit exit" $ed1.Stderr
    $lastEdit1 = Get-Content -LiteralPath (Join-Path $stateDir 'last_edit.json') -Raw | ConvertFrom-Json
    Assert-Eq "$($lastEdit1.singleFieldCount)" "1" "single edit sent 1 'image' field"
    Assert-Eq "$($lastEdit1.hasMask)" "True" "single edit sent 'mask' field"

    $maskCases = @(
        @{ Name = 'RGB'; Code = 1; Data = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC' },
        @{ Name = 'Gray alpha'; Code = 0; Data = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR4nGNgYAAAAAMAAbitOmMAAAAASUVORK5CYII=' },
        @{ Name = 'Transparent RGB'; Code = 0; Data = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAABnRSTlMAAAAAAABupgeRAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC' }
    )
    foreach ($maskCase in $maskCases) {
        [IO.File]::WriteAllBytes($maskPath, [Convert]::FromBase64String($maskCase.Data))
        $masked = Run-Ig $aerialEnv @('edit', '-Image', $img1Path, '-Mask', $maskPath, '-Prompt', 'Use this mask')
        Assert-Eq "$($masked.ExitCode)" "$($maskCase.Code)" "$($maskCase.Name) mask validation" $masked.Stderr
    }

    $editMultiOut = Join-Path $tempBase 'edit-multi.png'
    # Test comma-separated multi-image paths via -File (since PowerShell -File binds [string[]] arrays reliably via comma-delimited string or repeated flags)
    $edMulti = Run-Ig $aerialEnv @('edit', '-Image', "$img1Path,$img2Path", '-Prompt', 'Combine two refs', '-Out', $editMultiOut)
    Assert-Eq "$($edMulti.ExitCode)" "0" "aerial multi-image fallback edit exit" $edMulti.Stderr
    Assert-Eq (Test-Path -LiteralPath (Join-Path $stateDir 'saw_bracket_attempt.txt')).ToString() 'True' 'attempted image[] first'
    $lastEdit2 = Get-Content -LiteralPath (Join-Path $stateDir 'last_edit.json') -Raw | ConvertFrom-Json
    Assert-Eq "$($lastEdit2.singleFieldCount)" "2" "fallback sent 2 repeated 'image' fields"

    $offline = @{ AERIAL_BASE_URL = $closedOrigin }
    $ignored = Run-Ig $offline @('generate', '-Image', $img1Path, '-Prompt', 'Use this reference')
    Assert-Eq "$($ignored.ExitCode)" '1' 'generate rejects ignored reference'
    Assert-Match $ignored.Stderr 'edit' 'explain how to use reference images'
    $ignoredMask = Run-Ig $offline @('generate', '-Mask', $maskPath, '-Prompt', 'Use this mask')
    Assert-Eq "$($ignoredMask.ExitCode)" '1' 'generate rejects ignored mask'
    $missing = Run-Ig $offline @('edit', '-Prompt', 'No input')
    Assert-Eq "$($missing.ExitCode)" '1' 'edit needs an input'
    $emptyList = Run-Ig $aerialEnv @('edit', '-Image', ',,', '-Prompt', 'No paths')
    Assert-Eq "$($emptyList.ExitCode)" '1' 'empty path list rejected'

    # -------------------------------------------------------------------------
    # Test 4: OpenAI-compatible provider (auto fallback when Aerial closed: b64_json & url download)
    # -------------------------------------------------------------------------
    Write-Output "[4/6] Testing OpenAI-compatible provider (auto fallback, b64_json & url download)..."
    $closedAerialCfg = Join-Path $tempBase 'aerial-closed-cfg'
    New-Item -ItemType Directory -Path $closedAerialCfg -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $closedAerialCfg 'config.json'), "{`"host`":`"127.0.0.1`",`"port`":$closedPort}", $utf8NoBom)

    $openAiEnv = @{
        AERIAL_CONFIG_DIR = $closedAerialCfg
        OPENAI_API_KEY    = $secretOpenAiKey
        OPENAI_BASE_URL   = $mockOrigin
        IMAGEGEN_OUT_DIR  = $autoOutDir
    }
    $oaPre = Run-Ig $openAiEnv @('preflight')
    Assert-Eq "$($oaPre.ExitCode)" "0" "openai auto-fallback preflight exit" $oaPre.Stderr
    Assert-Eq $oaPre.Kv['PROVIDER'] 'openai-compatible' 'auto fell back to openai-compatible'
    Assert-Eq $oaPre.Kv['ENDPOINT_BASE'] "$mockOrigin/v1" 'normalized /v1 suffix'

    $oaB64 = Run-Ig $openAiEnv @('generate', '-Prompt', 'OpenAI b64 image', '-Model', 'gpt-image-1')
    Assert-Eq "$($oaB64.ExitCode)" "0" "openai b64 generate exit" $oaB64.Stderr
    Assert-Eq $oaB64.Kv['PROVIDER'] 'openai-compatible' 'openai b64 PROVIDER'

    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'openai_url', $utf8NoBom)
    $oaUrl = Run-Ig $openAiEnv @('generate', '-Provider', 'openai-compatible', '-Prompt', 'OpenAI URL download', '-Model', 'gpt-image-1')
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'normal', $utf8NoBom)
    Assert-Eq "$($oaUrl.ExitCode)" "0" "openai url fallback generate exit" $oaUrl.Stderr
    Assert-Eq (Test-Path -LiteralPath $oaUrl.Kv['OUTPUT_FILES'] -PathType Leaf).ToString() 'True' 'downloaded URL image saved'

    # -------------------------------------------------------------------------
    # Test 5: Gemini provider (auto fallback via GEMINI_API_KEY + GEMINI_BASE_URL: generate & edit)
    # -------------------------------------------------------------------------
    Write-Output "[5/6] Testing Gemini provider (auto fallback, generateContent inlineData generate & edit)..."
    $geminiEnv = @{
        AERIAL_CONFIG_DIR = $closedAerialCfg
        GEMINI_API_KEY    = $secretGeminiKey
        GEMINI_BASE_URL   = $mockOrigin
        IMAGEGEN_OUT_DIR  = $autoOutDir
    }
    $gemGen = Run-Ig $geminiEnv @('generate', '-Prompt', 'Gemini landscape', '-Size', '1536x1024')
    Assert-Eq "$($gemGen.ExitCode)" "0" "gemini auto-fallback generate exit" $gemGen.Stderr
    Assert-Eq $gemGen.Kv['PROVIDER'] 'gemini' 'gemini auto-detected PROVIDER'
    Assert-Eq $gemGen.Kv['MODEL'] 'gemini-2.5-flash-image' 'gemini default model'
    $lastGem1 = Get-Content -LiteralPath (Join-Path $stateDir 'last_gemini.json') -Raw | ConvertFrom-Json
    Assert-Eq "$($lastGem1.inlineCount)" "0" "gemini generate had 0 input images"
    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'extra', $utf8NoBom)
    $gemExtra = Run-Ig $geminiEnv @('generate', '-Provider', 'gemini', '-Prompt', 'One result')
    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'normal', $utf8NoBom)
    Assert-Eq $gemExtra.Kv['IMAGE_COUNT'] '1' 'gemini caps extra inline parts' $gemExtra.Stderr
    Assert-Eq "$($lastGem1.aspectRatio)" "3:2" "gemini mapped 1536x1024 to 3:2 aspect ratio"

    $gemEdit = Run-Ig $geminiEnv @('edit', '-Provider', 'gemini', '-Image', $img1Path, '-Prompt', 'Gemini restyle')
    Assert-Eq "$($gemEdit.ExitCode)" "0" "gemini edit exit" $gemEdit.Stderr
    $lastGem2 = Get-Content -LiteralPath (Join-Path $stateDir 'last_gemini.json') -Raw | ConvertFrom-Json
    Assert-Eq "$($lastGem2.inlineCount)" "1" "gemini edit sent 1 inlineData input image"

    # -------------------------------------------------------------------------
    # Test 6: Guardrails, Error Exit Codes (1, 2, 3, 4, 5) & Secret Redaction
    # -------------------------------------------------------------------------
    Write-Output "[6/6] Testing guardrails, exit codes (1/2/3/4/5) & stderr secret redaction..."

    # 6a. transparent + jpeg -> exit 1
    $badTransJpeg = Run-Ig $aerialEnv @('generate', '-Prompt', 'Bad combo', '-Background', 'transparent', '-OutputFormat', 'jpeg')
    Assert-Eq "$($badTransJpeg.ExitCode)" "1" "transparent + jpeg rejected with exit 1"

    # 6b. gpt-image-2.5-flare > 8,294,400 px (4096x4096) -> exit 1
    $badFlareSize = Run-Ig $aerialEnv @('generate', '-Prompt', 'Too huge', '-Size', '4096x4096')
    Assert-Eq "$($badFlareSize.ExitCode)" "1" "4096x4096 on flare rejected with exit 1"

    # 6c. Unreachable Aerial with no fallback keys -> exit 2
    $noProviderEnv = @{
        AERIAL_CONFIG_DIR = $closedAerialCfg
        IMAGEGEN_OUT_DIR  = $autoOutDir
    }
    $unreachableRes = Run-Ig $noProviderEnv @('preflight')
    Assert-Eq "$($unreachableRes.ExitCode)" "2" "unreachable with no fallback keys exits with 2"

    foreach ($provider in @('openai-compatible', 'gemini')) {
        $testEnv = @{ IMAGEGEN_API_KEY = $secretOpenAiKey }
        $offline = Run-Ig $testEnv @('preflight', '-Provider', $provider, '-BaseUrl', $closedOrigin)
        Assert-Eq "$($offline.ExitCode)" "2" "$provider unreachable" $offline.Stderr
        Assert-NotContains $offline.Stdout "READY" "unreachable provider"
        foreach ($mode in @('catalog_down', 'catalog_bad', 'catalog_empty')) {
            [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), $mode, $utf8NoBom)
            $probe = Run-Ig $testEnv @('preflight', '-Provider', $provider, '-BaseUrl', $mockOrigin)
            $expected = if ($mode -eq 'catalog_empty') { 3 } else { 5 }
            Assert-Eq "$($probe.ExitCode)" "$expected" "$provider $mode" $probe.Stderr
            Assert-NotContains $probe.Stdout "READY" "catalog check failed"
        }
    }
    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'normal', $utf8NoBom)

    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'generation_only', $utf8NoBom)
    $generationOnly = Run-Ig $aerialEnv @('preflight', '-Model', 'dall-e-3')
    Assert-Eq "$($generationOnly.ExitCode)" '0' 'Aerial generation-only catalog' $generationOnly.Stderr
    Assert-Eq $generationOnly.Kv['DEFAULT_GENERATION_MODEL'] 'dall-e-3' 'Aerial explicit generation model'
    Assert-Eq $generationOnly.Kv['DEFAULT_EDIT_MODEL'] '' 'no Aerial edit model'
    $noEdit = Run-Ig $aerialEnv @('edit', '-Image', $img1Path, '-Prompt', 'test', '-Model', 'dall-e-3')
    Assert-Eq "$($noEdit.ExitCode)" '3' 'Aerial missing edit route' $noEdit.Stderr
    $notAllowed = Run-Ig @{ AERIAL_CONFIG_DIR = $aerialCfgDir; IMAGEGEN_MODEL = 'unknown' } @('preflight')
    Assert-Eq "$($notAllowed.ExitCode)" '3' 'Aerial unknown configured model'
    $geminiOnly = Run-Ig $geminiEnv @('preflight', '-Provider', 'gemini', '-Model', 'models/imagen-4.0-generate-001')
    Assert-Eq $geminiOnly.Kv['DEFAULT_GENERATION_MODEL'] 'imagen-4.0-generate-001' 'Gemini normalized model'
    Assert-Eq $geminiOnly.Kv['DEFAULT_EDIT_MODEL'] '' 'Imagen lacks edit support'
    $badPosts = @(Get-Content -LiteralPath (Join-Path $stateDir 'requests.jsonl') | ConvertFrom-Json |
        Where-Object { $_.mode -eq 'generation_only' -and $_.method -eq 'POST' })
    Assert-Eq "$($badPosts.Count)" '0' 'unsupported edit was never submitted'
    $predicted = Run-Ig $geminiEnv @('generate', '-Provider', 'gemini', '-Prompt', 'test')
    Assert-Eq "$($predicted.ExitCode)" '0' 'default Gemini predict request' $predicted.Stderr
    Assert-Eq $predicted.Kv['MODEL'] 'imagen-4.0-generate-001' 'Gemini uses the preflight default'

    # 6d. Port conflict on explicit --provider aerial -> exit 2
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'port_conflict', $utf8NoBom)
    $conflictRes = Run-Ig $aerialEnv @('preflight', '-Provider', 'aerial')
    Assert-Eq "$($conflictRes.ExitCode)" "2" "port conflict exits with 2"

    # 6e. Auth 401 -> exit 3 AND API key scrubbed from stderr!
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'auth_401', $utf8NoBom)
    $authFail = Run-Ig $aerialEnv @('generate', '-Prompt', 'Auth fail test')
    Assert-Eq "$($authFail.ExitCode)" "3" "Aerial HTTP 401 exits with 3"
    Assert-NotContains $authFail.Stderr $secretAerialKey "aerial secret scrubbed on 401"

    $oaAuthFail = Run-Ig $openAiEnv @('generate', '-Prompt', 'OpenAI auth fail', '-Model', 'gpt-image-1')
    Assert-Eq "$($oaAuthFail.ExitCode)" "3" "OpenAI HTTP 401 exits with 3"
    Assert-NotContains $oaAuthFail.Stderr $secretOpenAiKey "OpenAI secret scrubbed on 401"
    Assert-Match $oaAuthFail.Stderr '\[REDACTED\]' "stderr contains [REDACTED] marker"

    # 6f. Content-policy 400 -> exit 4 AND API key scrubbed from stderr!
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'policy_400', $utf8NoBom)
    $policyFail = Run-Ig $aerialEnv @('generate', '-Prompt', 'Blocked prompt')
    Assert-Eq "$($policyFail.ExitCode)" "4" "Content-policy 400 exits with 4"
    Assert-NotContains $policyFail.Stderr $secretAerialKey "aerial secret scrubbed on policy 400"

    $gemPolicyFail = Run-Ig $geminiEnv @('generate', '-Prompt', 'Gemini safety block')
    Assert-Eq "$($gemPolicyFail.ExitCode)" "4" "Gemini IMAGE_SAFETY exits with 4"
    Assert-NotContains $gemPolicyFail.Stderr $secretGeminiKey "Gemini secret scrubbed on safety block"

    # 6g. Corrupt non-image bytes -> exit 5 (magic-byte check)
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'corrupt_bytes', $utf8NoBom)
    $corruptFail = Run-Ig $aerialEnv @('generate', '-Prompt', 'Corrupt image response')
    Assert-Eq "$($corruptFail.ExitCode)" "5" "Corrupt non-image bytes rejected with exit 5"
    [System.IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'normal', $utf8NoBom)

    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'bad_batch', $utf8NoBom)
    $first = Join-Path $tempBase 'batch-1.png'
    [IO.File]::WriteAllText($first, 'original')
    $batch = Run-Ig $aerialEnv @('generate', '-Prompt', 'Batch', '-N', '2', '-Out', (Join-Path $tempBase 'batch.png'), '-Force')
    Assert-Eq "$($batch.ExitCode)" '5' 'reject corrupt second result'
    Assert-Eq ([IO.File]::ReadAllText($first)) 'original' 'first destination preserved'
    [IO.File]::WriteAllText((Join-Path $stateDir 'mode.txt'), 'normal', $utf8NoBom)
    $wrong = Join-Path $tempBase 'result.jpg'
    $format = Run-Ig $aerialEnv @('generate', '-Prompt', 'Wrong format', '-Out', $wrong)
    Assert-Eq "$($format.ExitCode)" '5' 'reject PNG at JPEG path'
    Assert-Eq (Test-Path -LiteralPath $wrong).ToString() 'False' 'incorrect format never saved'

    $autoWrong = Join-Path $tempBase 'wrong-auto'
    $autoFormat = Run-Ig @{ AERIAL_CONFIG_DIR = $aerialCfgDir; IMAGEGEN_OUT_DIR = $autoWrong } @(
        'generate', '-Prompt', 'Wrong JPEG', '-OutputFormat', 'jpg')
    Assert-Eq "$($autoFormat.ExitCode)" '5' 'reject PNG when automatic name needs JPEG' $autoFormat.Stderr
    Assert-Eq (Test-Path -LiteralPath $autoWrong).ToString() 'False' 'wrong format skipped before directory creation'
    $dirWrong = New-Item -ItemType Directory -Path (Join-Path $tempBase 'wrong-dir')
    $dirFormat = Run-Ig $geminiEnv @('generate', '-Provider', 'gemini', '-Prompt', 'Wrong WebP',
        '-OutputFormat', 'webp', '-Out', $dirWrong.FullName)
    Assert-Eq "$($dirFormat.ExitCode)" '5' 'reject Gemini PNG in WebP output directory' $dirFormat.Stderr
    Assert-Eq "$(@(Get-ChildItem -LiteralPath $dirWrong.FullName).Count)" '0' 'wrong format left directory empty'

    Write-Output "ALL PowerShell imagegen tests passed!"
}
finally {
    if ($null -ne $mockProc -and -not $mockProc.HasExited) {
        try { $mockProc.Kill() } catch {}
    }
    Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue
}
