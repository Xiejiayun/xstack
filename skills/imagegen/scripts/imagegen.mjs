#!/usr/bin/env node
import crypto from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import https from "node:https";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";

const MAX_BODY_BYTES = 32 * 1024 * 1024; // 32 MiB (Aerial MAX_BODY_BYTES)
const MAX_RAW_UPLOAD_BYTES = 30 * 1024 * 1024; // Safe headroom for multipart boundaries/base64
const MAX_DOWNLOAD_BYTES = 32 * 1024 * 1024;
const FLARE_MAX_PIXELS = 8_294_400; // 3840x2160 cap on gpt-image-2.5-*

const VALID_ACTIONS = new Set(["preflight", "generate", "edit"]);
const VALID_PROVIDERS = new Set(["auto", "aerial", "openai-compatible", "gemini"]);
const VALID_QUALITIES = new Set(["low", "medium", "high", "auto"]);
const VALID_BACKGROUNDS = new Set(["transparent", "opaque", "auto"]);
const VALID_OUTPUT_FORMATS = new Set(["png", "webp", "jpeg"]);

const activeSecrets = new Set();

function registerSecret(val) {
  if (typeof val === "string") {
    const trimmed = val.trim();
    if (trimmed.length >= 4) {
      activeSecrets.add(trimmed);
    }
  }
}

function scrubSecrets(text) {
  let out = String(text ?? "");
  for (const secret of activeSecrets) {
    if (!secret) continue;
    out = out.split(secret).join("[REDACTED]");
    const enc = encodeURIComponent(secret);
    if (enc !== secret) {
      out = out.split(enc).join("[REDACTED]");
    }
  }
  out = out.replace(/(Bearer\s+)[A-Za-z0-9._~+/=-]{6,}/gi, "$1[REDACTED]");
  out = out.replace(/([?&](?:key|api_key)=)[^&\s"']+/gi, "$1[REDACTED]");
  return out;
}

function warn(msg) {
  process.stderr.write(`WARNING: ${scrubSecrets(msg)}\n`);
}

function fail(code, msg) {
  process.stderr.write(`ERROR: ${scrubSecrets(msg)}\n`);
  process.exit(code);
}

function emitKv(entries) {
  const lines = [];
  for (const [k, v] of entries) {
    if (v === undefined || v === null) continue;
    const cleanVal = String(v).replace(/[\r\n]+/g, " ").trim();
    lines.push(`${k}=${cleanVal}`);
  }
  process.stdout.write(`${lines.join("\n")}\n`);
}

function normalizeFlagName(arg) {
  if (!arg.startsWith("-")) return null;
  const stripped = arg.replace(/^-+/, "").toLowerCase().replace(/_/g, "-");
  const aliases = {
    action: "action",
    provider: "provider",
    prompt: "prompt",
    p: "prompt",
    "prompt-file": "prompt-file",
    promptfile: "prompt-file",
    image: "image",
    images: "image",
    i: "image",
    mask: "mask",
    out: "out",
    output: "out",
    o: "out",
    model: "model",
    m: "model",
    size: "size",
    quality: "quality",
    background: "background",
    "output-format": "output-format",
    outputformat: "output-format",
    format: "output-format",
    "output-compression": "output-compression",
    outputcompression: "output-compression",
    compression: "output-compression",
    n: "n",
    count: "n",
    "base-url": "base-url",
    baseurl: "base-url",
    "config-dir": "config-dir",
    configdir: "config-dir",
    timeout: "timeout",
    "timeout-seconds": "timeout",
    timeoutseconds: "timeout",
    force: "force",
    f: "force",
    help: "help",
    h: "help",
  };
  return Object.hasOwn(aliases, stripped) ? aliases[stripped] : null;
}

function printHelpAndExit(code = 0) {
  const help = [
    "Usage:",
    "  imagegen preflight [--provider <auto|aerial|openai-compatible|gemini>] [--base-url <url>] [--config-dir <dir>]",
    "  imagegen generate --prompt <text> [--prompt-file <file>] [--out <path>] [--provider <p>] [--model <id>]",
    "                    [--size <WxH|auto>] [--quality <low|medium|high|auto>] [--background <transparent|opaque|auto>]",
    "                    [--output-format <png|webp|jpeg>] [--output-compression <1..100>] [--n <1..10>] [--timeout <sec>] [--force]",
    "  imagegen edit --image <path> [--image <path2>] [--mask <mask.png>] --prompt <text> [--prompt-file <file>] [--out <path>]",
    "                [--provider <p>] [--model <id>] [--size <WxH|auto>] [--quality <low|medium|high|auto>]",
    "                [--background <transparent|opaque|auto>] [--output-format <png|webp|jpeg>] [--output-compression <1..100>]",
    "                [--n <1..10>] [--timeout <sec>] [--force]",
  ].join("\n");
  process.stderr.write(`${help}\n`);
  process.exit(code);
}

function parseIntegerOption(flag, raw, max) {
  const value = Number(raw);
  if (!/^\d+$/.test(raw.trim()) || !Number.isSafeInteger(value) || value < 1 || value > max) {
    fail(1, `Invalid --${flag} '${raw}'. Expected an integer from 1 to ${max}.`);
  }
  return value;
}

function parseCliArgs(argv) {
  const opts = {
    action: "",
    provider: "",
    prompt: "",
    promptFile: "",
    images: [],
    mask: "",
    out: "",
    model: "",
    size: "",
    quality: "",
    background: "",
    outputFormat: "",
    outputCompression: undefined,
    n: 1,
    baseUrl: "",
    configDir: "",
    timeoutSeconds: 300,
    force: false,
  };

  let i = 0;
  while (i < argv.length) {
    const raw = argv[i];
    if (raw === "--") {
      if (i + 1 < argv.length) fail(1, "Unexpected arguments after '--'.");
      break;
    }

    let flagPart = raw;
    let inlineVal = undefined;
    if (raw.startsWith("-") && raw.includes("=")) {
      const eqIdx = raw.indexOf("=");
      flagPart = raw.slice(0, eqIdx);
      inlineVal = raw.slice(eqIdx + 1);
    }

    if (!raw.startsWith("-")) {
      if (!opts.action) {
        opts.action = raw.toLowerCase().trim();
        i += 1;
        continue;
      }
      fail(1, `Unexpected positional argument: '${raw}'`);
    }

    const flag = normalizeFlagName(flagPart);
    if (!flag) {
      fail(1, `Unknown option: '${flagPart}'`);
    }

    if (flag === "help") {
      printHelpAndExit(0);
    }

    if (flag === "force") {
      if (inlineVal !== undefined) {
        const v = inlineVal.toLowerCase();
        if (!["true", "1", "yes", "false", "0", "no"].includes(v)) {
          fail(1, "Invalid --force value. Expected true or false.");
        }
        opts.force = v === "true" || v === "1" || v === "yes";
      } else {
        opts.force = true;
      }
      i += 1;
      continue;
    }

    // A quoted shell token no longer carries its quotes here. Use --name=value
    // for literal flag-like strings, and leave negative numbers to the validator.
    const val = inlineVal ?? argv[++i];
    if (!val?.trim() || (inlineVal === undefined &&
        (val.startsWith("--") || normalizeFlagName(val.split("=", 1)[0])))) {
      fail(1, `Option '${flagPart}' requires a value. Use ${flagPart}=<value> for a literal option.`);
    }
    switch (flag) {
      case "action":
        opts.action = val.toLowerCase().trim();
        break;
      case "provider":
        opts.provider = val.toLowerCase().trim();
        break;
      case "prompt":
        opts.prompt = val;
        break;
      case "prompt-file":
        opts.promptFile = val;
        break;
      case "image":
        opts.images.push(val.trim());
        break;
      case "mask":
        opts.mask = val.trim();
        break;
      case "out":
        opts.out = val.trim();
        break;
      case "model":
        opts.model = val.trim();
        break;
      case "size":
        opts.size = val.trim();
        break;
      case "quality":
        opts.quality = val.toLowerCase().trim();
        break;
      case "background":
        opts.background = val.toLowerCase().trim();
        break;
      case "output-format":
        opts.outputFormat = val.toLowerCase().trim();
        break;
      case "output-compression":
        opts.outputCompression = parseIntegerOption(flag, val, 100);
        break;
      case "n":
        opts.n = parseIntegerOption(flag, val, 10);
        break;
      case "base-url":
        opts.baseUrl = val.trim();
        break;
      case "config-dir":
        opts.configDir = val.trim();
        break;
      case "timeout":
        // Node clamps delays above a signed 32-bit millisecond value to 1 ms.
        opts.timeoutSeconds = parseIntegerOption(flag, val, Math.floor(0x7fffffff / 1000));
        break;
      default:
        fail(1, `Unhandled option: '${flag}'`);
    }
    i += 1;
  }

  if (!opts.action) {
    fail(1, "Missing subcommand. Expected one of: preflight, generate, edit.");
  }
  if (!VALID_ACTIONS.has(opts.action)) {
    fail(1, `Invalid subcommand '${opts.action}'. Expected one of: preflight, generate, edit.`);
  }
  if (opts.action !== "edit" && (opts.images.length || opts.mask)) {
    fail(1, "--image and --mask require the 'edit' subcommand. Use edit --image <path> --prompt <text>.");
  }
  if (opts.action === "edit" && !opts.images.length) {
    fail(1, "Subcommand 'edit' requires at least one input image via --image <path>.");
  }
  return opts;
}

function isLoopbackHost(hostname) {
  const h = String(hostname || "").toLowerCase().replace(/^\[|\]$/g, "");
  return h === "127.0.0.1" || h === "localhost" || h === "::1" || h.startsWith("127.");
}

function parseHttpUrl(rawUrl, contextLabel = "URL") {
  let u;
  try {
    u = new URL(rawUrl);
  } catch {
    fail(1, `Invalid ${contextLabel}: '${rawUrl}'`);
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") {
    fail(1, `Unsupported protocol in ${contextLabel} '${rawUrl}' (expected http:// or https://).`);
  }
  return u;
}

/**
 * Direct HTTP/HTTPS request that bypasses HTTP_PROXY/HTTPS_PROXY on loopback hosts
 * and uses native fetch elsewhere when appropriate (or direct node:http/https).
 * Using node:http / node:https directly on loopback guarantees 127.0.0.1/localhost
 * never routes through corporate or system HTTP_PROXY!
 */
function requestDirect(urlObj, { method = "GET", headers = {}, body = null, timeoutMs = 5000, maxBytes = MAX_DOWNLOAD_BYTES } = {}) {
  const transport = urlObj.protocol === "https:" ? https : http;
  const reqHeaders = { ...headers };
  if (body && reqHeaders["content-length"] === undefined && reqHeaders["Content-Length"] === undefined) {
    reqHeaders["Content-Length"] = String(Buffer.byteLength(body));
  }

  return new Promise((resolve, reject) => {
    let settled = false;
    const done = (fn, arg) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      fn(arg);
    };

    const req = transport.request(
      urlObj,
      {
        method,
        headers: reqHeaders,
        agent: false,
      },
      (res) => {
        const chunks = [];
        let total = 0;
        res.on("data", (chunk) => {
          total += chunk.length;
          if (total > maxBytes) {
            req.destroy(Object.assign(new Error(`Response exceeded maximum size of ${maxBytes} bytes`), { code: "EMAXBYTES" }));
            return;
          }
          chunks.push(chunk);
        });
        res.on("end", () => {
          const buffer = Buffer.concat(chunks, total);
          done(resolve, {
            status: res.statusCode || 0,
            headers: res.headers || {},
            buffer,
            text() {
              return buffer.toString("utf8");
            },
            json() {
              return JSON.parse(buffer.toString("utf8"));
            },
          });
        });
        res.on("error", (err) => done(reject, err));
      }
    );

    const timer = setTimeout(() => {
      req.destroy(Object.assign(new Error(`Request timed out after ${timeoutMs}ms`), { code: "ETIMEDOUT" }));
    }, timeoutMs);

    req.on("error", (err) => done(reject, err));
    if (body) {
      req.write(body);
    }
    req.end();
  });
}

async function sendHttpRequest(rawUrl, { method = "GET", headers = {}, body = null, timeoutMs = 5000, maxBytes = MAX_DOWNLOAD_BYTES } = {}) {
  const urlObj = rawUrl instanceof URL ? rawUrl : parseHttpUrl(rawUrl);
  if (isLoopbackHost(urlObj.hostname)) {
    return requestDirect(urlObj, { method, headers, body, timeoutMs, maxBytes });
  }

  // Non-loopback: use global fetch if proxy env is configured, else direct node:https/http
  // (Node's global fetch respects env dispatcher if configured, or standard DNS/TLS)
  const hasProxyEnv = Boolean(
    process.env.HTTPS_PROXY || process.env.https_proxy || process.env.HTTP_PROXY || process.env.http_proxy
  );
  if (!hasProxyEnv) {
    return requestDirect(urlObj, { method, headers, body, timeoutMs, maxBytes });
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(Object.assign(new Error(`Request timed out after ${timeoutMs}ms`), { code: "ETIMEDOUT" })), timeoutMs);
  try {
    const res = await fetch(urlObj, {
      method,
      headers,
      body,
      redirect: "error",
      signal: controller.signal,
    });
    const reader = res.body?.getReader();
    const chunks = [];
    let total = 0;
    if (reader) {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.byteLength;
        if (total > maxBytes) {
          throw Object.assign(new Error(`Response exceeded maximum size of ${maxBytes} bytes`), { code: "EMAXBYTES" });
        }
        chunks.push(Buffer.from(value));
      }
    }
    const buffer = Buffer.concat(chunks, total);
    const plainHeaders = {};
    res.headers.forEach((v, k) => {
      plainHeaders[k.toLowerCase()] = v;
    });
    return {
      status: res.status,
      headers: plainHeaders,
      buffer,
      text() {
        return buffer.toString("utf8");
      },
      json() {
        return JSON.parse(buffer.toString("utf8"));
      },
    };
  } finally {
    clearTimeout(timer);
  }
}

function resolveAerialConfigDir(explicitDir) {
  const override = (explicitDir || process.env.AERIAL_CONFIG_DIR || "").trim();
  if (override) return path.resolve(override);
  if (process.platform === "darwin") {
    return path.join(os.homedir(), "Library", "Application Support", "aerial");
  }
  if (process.platform === "win32") {
    const appData = process.env.APPDATA || path.join(os.homedir(), "AppData", "Roaming");
    return path.join(appData, "aerial");
  }
  const xdg = process.env.XDG_CONFIG_HOME || path.join(os.homedir(), ".config");
  return path.join(xdg, "aerial");
}

function normalizeOrigin(rawUrl) {
  const u = parseHttpUrl(rawUrl, "base URL");
  let pathname = u.pathname.replace(/\/+$/, "");
  if (pathname.toLowerCase().endsWith("/v1")) {
    pathname = pathname.slice(0, -3);
  }
  return `${u.origin}${pathname}`;
}

function normalizeOpenAiApiBase(rawUrl) {
  const u = parseHttpUrl(rawUrl, "OpenAI-compatible base URL");
  let pathname = u.pathname.replace(/\/+$/, "");
  if (!pathname) {
    pathname = "/v1";
  } else if (!/\/v\d+(?:beta\d*)?$/i.test(pathname)) {
    // If user passed https://host or https://host/openai without /v1, append /v1
    // unless pathname already ends with /v1, /v2, /v1beta, etc.
    pathname = `${pathname}/v1`;
  }
  return `${u.origin}${pathname}`;
}

function normalizeGeminiApiBase(rawUrl) {
  const u = parseHttpUrl(rawUrl, "Gemini base URL");
  let pathname = u.pathname.replace(/\/+$/, "");
  if (!pathname) {
    pathname = "/v1beta";
  } else if (!/\/v\d+(?:alpha|beta\d*)?$/i.test(pathname)) {
    pathname = `${pathname}/v1beta`;
  }
  return `${u.origin}${pathname}`;
}

function resolveAerialOrigin(explicitBaseUrl, cfgDir) {
  const raw = (explicitBaseUrl || process.env.IMAGEGEN_BASE_URL || process.env.AERIAL_BASE_URL || "").trim();
  if (raw) {
    return normalizeOrigin(raw);
  }
  const cfgPath = path.join(cfgDir, "config.json");
  if (fs.existsSync(cfgPath)) {
    try {
      const cfg = JSON.parse(fs.readFileSync(cfgPath, "utf8"));
      if (cfg && cfg.host && cfg.port) {
        const host = cfg.host === "0.0.0.0" ? "127.0.0.1" : cfg.host;
        return `http://${host}:${cfg.port}`;
      }
    } catch {
      // Ignore malformed config.json and fall back to default
    }
  }
  return "http://127.0.0.1:18181";
}

function resolveAerialApiKey(cfgDir, { allowCliFallback = true } = {}) {
  const candidates = [process.env.IMAGEGEN_API_KEY, process.env.AERIAL_API_KEY];
  for (const c of candidates) {
    if (c && c.trim()) {
      const k = c.trim();
      registerSecret(k);
      return k;
    }
  }
  const keyFile = path.join(cfgDir, "api_key");
  if (fs.existsSync(keyFile)) {
    try {
      const stored = fs.readFileSync(keyFile, "utf8").trim();
      if (stored) {
        registerSecret(stored);
        return stored;
      }
    } catch {
      // Fall through
    }
  }
  if (!allowCliFallback) return "";
  const bins = process.platform === "win32" ? ["aerial.cmd", "aerial"] : ["aerial"];
  for (const bin of bins) {
    try {
      const out = execFileSync(bin, ["--config-dir", cfgDir, "key", "print"], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "ignore"],
        timeout: 4000,
        windowsHide: true,
      }).trim();
      if (out) {
        registerSecret(out);
        return out;
      }
    } catch {
      // Ignore missing CLI
    }
  }
  return "";
}

function resolveOpenAiApiKey() {
  const k = (process.env.IMAGEGEN_API_KEY || process.env.OPENAI_API_KEY || "").trim();
  if (k) registerSecret(k);
  return k;
}

function resolveGeminiApiKey() {
  const k = (process.env.IMAGEGEN_API_KEY || process.env.GEMINI_API_KEY || process.env.GOOGLE_API_KEY || "").trim();
  if (k) registerSecret(k);
  return k;
}

async function probeAerialHealth(originUrl, timeoutMs) {
  const healthUrl = `${originUrl.replace(/\/+$/, "")}/health`;
  try {
    const res = await sendHttpRequest(healthUrl, { method: "GET", timeoutMs });
    if (res.status === 200) {
      let parsed = null;
      try {
        parsed = res.json();
      } catch {
        return { ok: false, reason: "non_json", status: res.status };
      }
      if (parsed && parsed.service === "aerial" && parsed.ok !== false) {
        return { ok: true, data: parsed };
      }
      return { ok: false, reason: "port_conflict", status: res.status, data: parsed };
    }
    return { ok: false, reason: "bad_status", status: res.status };
  } catch (err) {
    return { ok: false, reason: "unreachable", error: err };
  }
}

function getAerialStartHint() {
  if (process.platform === "linux") {
    return "aerial start";
  }
  return "aerial service start (or aerial service install)";
}

async function resolveProvider(opts) {
  const cfgDir = resolveAerialConfigDir(opts.configDir);

  // Register any env keys early so they can never leak in error messages
  registerSecret(process.env.IMAGEGEN_API_KEY);
  registerSecret(process.env.AERIAL_API_KEY);
  registerSecret(process.env.OPENAI_API_KEY);
  registerSecret(process.env.GEMINI_API_KEY);
  registerSecret(process.env.GOOGLE_API_KEY);

  const requestedRaw = (opts.provider || process.env.IMAGEGEN_PROVIDER || "auto").toLowerCase().trim();
  if (!VALID_PROVIDERS.has(requestedRaw)) {
    fail(1, `Invalid provider '${requestedRaw}'. Expected one of: auto, aerial, openai-compatible, gemini.`);
  }

  const explicitBase = (opts.baseUrl || process.env.IMAGEGEN_BASE_URL || "").trim();
  const hasOpenAiEnv = Boolean((process.env.OPENAI_API_KEY || "").trim() || (process.env.OPENAI_BASE_URL || "").trim());
  const hasGeminiEnv = Boolean(
    (process.env.GEMINI_API_KEY || "").trim() ||
      (process.env.GOOGLE_API_KEY || "").trim() ||
      (process.env.GEMINI_BASE_URL || "").trim()
  );

  // Compute available providers hint list
  const availableProviders = [];

  if (requestedRaw === "aerial") {
    const origin = resolveAerialOrigin(opts.baseUrl, cfgDir);
    const probe = await probeAerialHealth(origin, 5000);
    if (!probe.ok) {
      if (probe.reason === "port_conflict") {
        fail(2, `Port conflict at ${origin}/health: another service is listening (expected {"service":"aerial"}).`);
      }
      fail(2, `Local Aerial proxy is unreachable at ${origin}/health. Start it with '${getAerialStartHint()}' or pass --provider <openai-compatible|gemini>.`);
    }
    availableProviders.push("aerial");
    if (hasOpenAiEnv) availableProviders.push("openai-compatible");
    if (hasGeminiEnv) availableProviders.push("gemini");
    return {
      provider: "aerial",
      cfgDir,
      aerialOrigin: origin,
      endpointBase: `${origin}/v1`,
      availableProviders,
    };
  }

  if (requestedRaw === "openai-compatible") {
    const rawBase = explicitBase || (process.env.OPENAI_BASE_URL || "").trim() || "https://api.openai.com/v1";
    const apiBase = normalizeOpenAiApiBase(rawBase);
    availableProviders.push("openai-compatible");
    if (hasGeminiEnv) availableProviders.push("gemini");
    return {
      provider: "openai-compatible",
      cfgDir,
      endpointBase: apiBase,
      availableProviders,
    };
  }

  if (requestedRaw === "gemini") {
    const rawBase = explicitBase || (process.env.GEMINI_BASE_URL || "").trim() || "https://generativelanguage.googleapis.com/v1beta";
    const apiBase = normalizeGeminiApiBase(rawBase);
    availableProviders.push("gemini");
    if (hasOpenAiEnv) availableProviders.push("openai-compatible");
    return {
      provider: "gemini",
      cfgDir,
      endpointBase: apiBase,
      availableProviders,
    };
  }

  // requestedRaw === "auto"
  // Step 2 of auto order: If -BaseUrl / $IMAGEGEN_BASE_URL is set
  if (explicitBase) {
    const parsedBase = parseHttpUrl(explicitBase, "base URL");
    if (parsedBase.hostname.toLowerCase().includes("generativelanguage.googleapis.com")) {
      const apiBase = normalizeGeminiApiBase(explicitBase);
      availableProviders.push("gemini");
      if (hasOpenAiEnv) availableProviders.push("openai-compatible");
      return {
        provider: "gemini",
        cfgDir,
        endpointBase: apiBase,
        availableProviders,
      };
    }

    const candidateOrigin = normalizeOrigin(explicitBase);
    const probe = await probeAerialHealth(candidateOrigin, 1800);
    if (probe.ok) {
      availableProviders.push("aerial");
      if (hasOpenAiEnv) availableProviders.push("openai-compatible");
      if (hasGeminiEnv) availableProviders.push("gemini");
      return {
        provider: "aerial",
        cfgDir,
        aerialOrigin: candidateOrigin,
        endpointBase: `${candidateOrigin}/v1`,
        availableProviders,
      };
    }

    const apiBase = normalizeOpenAiApiBase(explicitBase);
    availableProviders.push("openai-compatible");
    if (hasGeminiEnv) availableProviders.push("gemini");
    return {
      provider: "openai-compatible",
      cfgDir,
      endpointBase: apiBase,
      availableProviders,
    };
  }

  // Step 3 of auto order: Probe local Aerial GET <aerialOrigin>/health (quick ~1.5-2s probe)
  const aerialOrigin = resolveAerialOrigin("", cfgDir);
  const aerialProbe = await probeAerialHealth(aerialOrigin, 1800);
  if (aerialProbe.ok) {
    availableProviders.push("aerial");
    if (hasOpenAiEnv) availableProviders.push("openai-compatible");
    if (hasGeminiEnv) availableProviders.push("gemini");
    return {
      provider: "aerial",
      cfgDir,
      aerialOrigin,
      endpointBase: `${aerialOrigin}/v1`,
      availableProviders,
    };
  }

  // Step 4: Else if $OPENAI_API_KEY or $OPENAI_BASE_URL is set -> openai-compatible
  if (hasOpenAiEnv) {
    const rawBase = (process.env.OPENAI_BASE_URL || "").trim() || "https://api.openai.com/v1";
    const apiBase = normalizeOpenAiApiBase(rawBase);
    availableProviders.push("openai-compatible");
    if (hasGeminiEnv) availableProviders.push("gemini");
    return {
      provider: "openai-compatible",
      cfgDir,
      endpointBase: apiBase,
      availableProviders,
    };
  }

  // Step 5: Else if $GEMINI_API_KEY or $GOOGLE_API_KEY (or $GEMINI_BASE_URL with key) is set -> gemini
  if ((process.env.GEMINI_API_KEY || "").trim() || (process.env.GOOGLE_API_KEY || "").trim()) {
    const rawBase = (process.env.GEMINI_BASE_URL || "").trim() || "https://generativelanguage.googleapis.com/v1beta";
    const apiBase = normalizeGeminiApiBase(rawBase);
    availableProviders.push("gemini");
    return {
      provider: "gemini",
      cfgDir,
      endpointBase: apiBase,
      availableProviders,
    };
  }

  // Step 6: Fail fast with exit 2 and setup hints
  fail(
    2,
    [
      `No image generation provider is reachable or configured (probed local Aerial at ${aerialOrigin}/health).`,
      `Configure one of the following:`,
      `  1. Start local Aerial proxy: ${getAerialStartHint()}`,
      `  2. OpenAI-compatible gateway: set IMAGEGEN_BASE_URL + IMAGEGEN_API_KEY (or OPENAI_API_KEY)`,
      `  3. Google Gemini API: set GEMINI_API_KEY (or GOOGLE_API_KEY)`,
    ].join("\n")
  );
}

function classifyUpstreamHttpError(status, bodyText, providerName) {
  let parsed = null;
  try {
    parsed = JSON.parse(bodyText);
  } catch {
    // Plain text or HTML error
  }

  const errObj = parsed?.error || parsed;
  const errCode = String(errObj?.code || errObj?.status || errObj?.type || "").toLowerCase();
  const aerialStatus = String(errObj?.aerial?.status || "").toLowerCase();
  const errMsg = String(errObj?.message || bodyText || `HTTP ${status}`).trim();

  // Auth / entitlement errors -> exit 3
  if (
    status === 401 ||
    status === 403 ||
    aerialStatus === "login_required" ||
    aerialStatus === "upstream_auth_failed" ||
    aerialStatus === "upstream_access_denied" ||
    (status === 503 && (aerialStatus.includes("login") || aerialStatus.includes("auth") || /github token|login/i.test(errMsg)))
  ) {
    const hint =
      providerName === "aerial"
        ? " (Hint: verify local Aerial key or run 'aerial login' to refresh Copilot authentication.)"
        : " (Hint: verify your API key and model permissions.)";
    return { exitCode: 3, message: `Authentication/authorization failed (${status}) on ${providerName}: ${errMsg}${hint}` };
  }

  // Safety / content policy / moderation -> exit 4
  const safetyPattern =
    /moderation|content_policy|safety|blocked|prohibited|violat(?:es|ion)|nsfw|rai_media_filtered|image_safety|policy_violation/i;
  if (
    (status === 400 || status === 422) &&
    (safetyPattern.test(errCode) || safetyPattern.test(errMsg))
  ) {
    return {
      exitCode: 4,
      message: `Content policy / safety rejection (${status}) from ${providerName}: ${errMsg}. Do not blind-retry; revise the prompt or input image.`,
    };
  }

  // Other errors -> exit 5 (429, 5xx, upstream 400 validation, etc.)
  return {
    exitCode: 5,
    message: `Upstream ${providerName} request failed (HTTP ${status}): ${errMsg.slice(0, 600)}`,
  };
}

async function fetchAerialModels(ctx, apiKey) {
  const headers = { Accept: "application/json" };
  if (apiKey) {
    headers.Authorization = `Bearer ${apiKey}`;
  }
  const url = `${ctx.endpointBase}/models`;
  let res;
  try {
    res = await sendHttpRequest(url, { method: "GET", headers, timeoutMs: 15000 });
  } catch (err) {
    fail(2, `Failed to query Aerial model catalog at ${url}: ${err.message}`);
  }

  if (res.status !== 200) {
    const classified = classifyUpstreamHttpError(res.status, res.text(), "aerial");
    fail(classified.exitCode, classified.message);
  }

  let payload;
  try {
    payload = res.json();
  } catch {
    fail(5, `Aerial ${url} returned invalid JSON.`);
  }

  const list = Array.isArray(payload?.data) ? payload.data : [];
  const genModels = [];
  const editModels = [];

  for (const m of list) {
    if (!m || typeof m.id !== "string") continue;
    const routes = Array.isArray(m?.aerial?.routes) ? m.aerial.routes : [];
    const endpoints = Array.isArray(m?.supported_endpoints) ? m.supported_endpoints : [];
    const isGen = routes.includes("image_generation") || endpoints.includes("/v1/images/generations");
    const isEdit = routes.includes("image_edit") || endpoints.includes("/v1/images/edits");
    if (isGen) genModels.push(m.id);
    if (isEdit) editModels.push(m.id);
  }

  return { genModels, editModels, allModels: list.map((m) => m?.id).filter(Boolean) };
}

// Only discovery during a generation request may fall back to a default model.
// A readiness check must have a valid response from the configured endpoint.
async function fetchModelList(ctx, apiKey, { optional = false } = {}) {
  const gemini = ctx.provider === "gemini";
  const headers = { Accept: "application/json" };
  if (gemini) headers["x-goog-api-key"] = apiKey;
  else if (apiKey) headers.Authorization = `Bearer ${apiKey}`;

  let res;
  try {
    res = await sendHttpRequest(`${ctx.endpointBase}/models`, { headers, timeoutMs: 6000 });
  } catch (err) {
    if (optional) return [];
    const code = ["ENOTFOUND", "ECONNREFUSED", "EHOSTUNREACH", "ENETUNREACH"].includes(err.code) ? 2 : 5;
    fail(code, `Could not reach the ${ctx.provider} model catalog: ${err.message}`);
  }
  if (res.status !== 200) {
    if (optional && res.status !== 401 && res.status !== 403) return [];
    const classified = classifyUpstreamHttpError(res.status, res.text(), ctx.provider);
    fail(classified.exitCode, classified.message);
  }

  let payload;
  try {
    payload = res.json();
  } catch {
    if (optional) return [];
    fail(5, `Invalid JSON in the ${ctx.provider} model catalog.`);
  }
  const list = gemini ? payload?.models : payload?.data;
  if (Array.isArray(list)) return list;
  if (optional) return [];
  fail(5, `Missing model list in the ${ctx.provider} catalog response.`);
}

async function fetchOpenAiCompatibleModels(ctx, apiKey, options) {
  const list = await fetchModelList(ctx, apiKey, options);
  const genModels = [];
  const editModels = [];
  const imageIdPattern = /(gpt-image|dall-e|flux|imagen|sdxl|stable-diffusion|ideogram|recraft|playground|seedream|wanx|kolors|qwen-image|image)/i;
  for (const m of list) {
    if (!m || typeof m.id !== "string") continue;
    const id = m.id;
    if (/embed|audio|whisper|tts|moderation|realtime|transcribe/i.test(id)) continue;
    const routes = Array.isArray(m?.aerial?.routes) ? m.aerial.routes : [];
    const modality = String(m?.architecture?.modality || m?.capabilities?.type || "").toLowerCase();
    if (routes.includes("image_generation") || modality.includes("image") || imageIdPattern.test(id)) {
      genModels.push(id);
      if (!/dall-e-3/i.test(id)) {
        editModels.push(id);
      }
    }
  }
  return { genModels, editModels };
}

async function fetchGeminiModels(ctx, apiKey) {
  const models = await fetchModelList(ctx, apiKey);
  const genModels = [];
  const editModels = [];
  for (const m of models) {
    const rawName = typeof m?.name === "string" ? m.name.replace(/^models\//, "") : "";
    if (!rawName) continue;
    if (/(image|imagen)/i.test(rawName)) {
      genModels.push(rawName);
      if (!/^imagen-/i.test(rawName)) {
        editModels.push(rawName);
      }
    }
  }
  return { genModels, editModels };
}

function detectImageFormat(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < 4) return null;
  if (
    buf.length >= 8 &&
    buf[0] === 0x89 &&
    buf[1] === 0x50 &&
    buf[2] === 0x4e &&
    buf[3] === 0x47 &&
    buf[4] === 0x0d &&
    buf[5] === 0x0a &&
    buf[6] === 0x1a &&
    buf[7] === 0x0a
  ) {
    return "png";
  }
  if (
    buf.length >= 12 &&
    buf.toString("ascii", 0, 4) === "RIFF" &&
    buf.toString("ascii", 8, 12) === "WEBP"
  ) {
    return "webp";
  }
  if (buf.length >= 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) {
    return "jpeg";
  }
  return null;
}

// Inspect transparency metadata only. Never inflate the input just to validate a mask.
function hasPngTransparency(bytes) {
  if (bytes.length < 33 || bytes.readUInt32BE(8) !== 13 || bytes.toString("ascii", 12, 16) !== "IHDR") {
    return false;
  }
  const type = bytes[25];
  let hasAlpha = type === 4 || type === 6; // grayscale + alpha or RGBA
  for (let offset = 33; offset + 12 <= bytes.length; ) {
    const length = bytes.readUInt32BE(offset);
    const next = offset + length + 12;
    if (next > bytes.length) return false;
    const chunk = bytes.toString("ascii", offset + 4, offset + 8);
    if (chunk === "IDAT") return hasAlpha;
    if (chunk === "IEND") return false;
    if (chunk === "tRNS") {
      // A transparent grayscale or RGB value, or a palette with a non-opaque entry.
      hasAlpha = (type === 0 && length === 2) || (type === 2 && length === 6) ||
        (type === 3 && length <= 256 && bytes.subarray(offset + 8, next - 4).some(a => a < 255));
    }
    offset = next;
  }
  return false;
}

function formatToMime(fmt) {
  switch (fmt) {
    case "png":
      return "image/png";
    case "webp":
      return "image/webp";
    case "jpeg":
      return "image/jpeg";
    default:
      return "application/octet-stream";
  }
}

function extFromFormat(fmt) {
  if (fmt === "jpeg") return "jpg";
  if (fmt === "webp") return "webp";
  return "png";
}

function inferFormatFromOutPath(outPath) {
  if (!outPath) return "";
  const ext = path.extname(outPath).toLowerCase();
  if (ext === ".png") return "png";
  if (ext === ".webp") return "webp";
  if (ext === ".jpg" || ext === ".jpeg") return "jpeg";
  return "";
}

function formatTimestamp(date = new Date()) {
  const pad = (n) => String(n).padStart(2, "0");
  const yyyy = date.getFullYear();
  const mm = pad(date.getMonth() + 1);
  const dd = pad(date.getDate());
  const hh = pad(date.getHours());
  const min = pad(date.getMinutes());
  const ss = pad(date.getSeconds());
  return `${yyyy}${mm}${dd}-${hh}${min}${ss}`;
}

function resolvePrompt(opts) {
  let p = opts.prompt || "";
  if (opts.promptFile) {
    const filePath = path.resolve(opts.promptFile);
    if (!fs.existsSync(filePath)) {
      fail(1, `Prompt file not found: ${filePath}`);
    }
    const fromFile = fs.readFileSync(filePath, "utf8").trim();
    p = p ? `${p}\n${fromFile}` : fromFile;
  }
  p = p.trim();
  if (!p) {
    fail(1, "Missing prompt. Pass --prompt <text> or --prompt-file <path>.");
  }
  return p;
}

function validateAndNormalizeGenerationParams(opts, modelId) {
  const inferredFmt = inferFormatFromOutPath(opts.out);
  let outputFormat = opts.outputFormat || inferredFmt || "png";
  if (outputFormat === "jpg") outputFormat = "jpeg";
  if (!VALID_OUTPUT_FORMATS.has(outputFormat)) {
    fail(1, `Invalid output format '${outputFormat}'. Expected one of: png, webp, jpeg.`);
  }

  // If explicit --out has an image extension that conflicts with explicit --output-format, warn or align
  if (opts.outputFormat && inferredFmt && inferredFmt !== outputFormat) {
    fail(
      1,
      `Output file extension (${path.extname(opts.out)}) conflicts with --output-format '${outputFormat}'. Match the extension or omit --output-format.`
    );
  }

  const quality = opts.quality || "";
  if (quality && !VALID_QUALITIES.has(quality)) {
    fail(1, `Invalid quality '${quality}'. Expected one of: low, medium, high, auto.`);
  }

  const background = opts.background || "";
  if (background && !VALID_BACKGROUNDS.has(background)) {
    fail(1, `Invalid background '${background}'. Expected one of: transparent, opaque, auto.`);
  }

  if (background === "transparent" && outputFormat === "jpeg") {
    fail(1, "Transparent background cannot be saved as JPEG (JPEG has no alpha channel). Use --output-format png or webp.");
  }

  const { outputCompression, n } = opts;
  if (outputCompression !== undefined && outputFormat === "png") {
    fail(1, "--output-compression is only supported with --output-format webp or jpeg (not png).");
  }

  const size = opts.size || "";
  if (size && size.toLowerCase() !== "auto") {
    const m = /^(\d+)x(\d+)$/i.exec(size);
    if (!m) {
      fail(1, `Invalid --size '${size}'. Expected 'WxH' (e.g. 1024x1024, 1536x1536, 3840x2160) or 'auto'.`);
    }
    const w = Number.parseInt(m[1], 10);
    const h = Number.parseInt(m[2], 10);
    if (!Number.isSafeInteger(w) || !Number.isSafeInteger(h) || w <= 0 || h <= 0) {
      fail(1, `Invalid --size '${size}'. Dimensions must be positive integers.`);
    }
    const totalPixels = w * h;
    if (/^gpt-image-2\.5/i.test(modelId || "")) {
      if (w === 2048 && h === 2048) {
        fail(1, `Size '2048x2048' is unsupported on '${modelId}'. Use '1536x1536' (HD square) or '3840x2160' (4K widescreen).`);
      }
      if (totalPixels > FLARE_MAX_PIXELS) {
        fail(
          1,
          `Size '${size}' (${totalPixels.toLocaleString("en-US")} px) exceeds '${modelId}' maximum of ${FLARE_MAX_PIXELS.toLocaleString("en-US")} pixels (3840x2160). Use '1536x1536' or '3840x2160'.`
        );
      }
    }
  }

  return {
    outputFormat,
    quality,
    background,
    outputCompression,
    n,
    size: size ? size.toLowerCase() : "",
  };
}

function loadInputImagesAndMask(opts) {
  // Support comma/semicolon-separated paths only when the literal path doesn't exist
  const expandedPaths = [];
  for (const rawItem of opts.images) {
    if (fs.existsSync(rawItem)) {
      expandedPaths.push(rawItem);
    } else if (rawItem.includes(",") || rawItem.includes(";")) {
      const parts = rawItem.split(/[;,]/).map((s) => s.trim()).filter(Boolean);
      if (!parts.length) fail(1, "Expected at least one path in --image.");
      expandedPaths.push(...parts);
    } else {
      expandedPaths.push(rawItem);
    }
  }

  let totalRawBytes = 0;
  const loadedImages = [];

  for (const imgPathRaw of expandedPaths) {
    const absPath = path.resolve(imgPathRaw);
    if (!fs.existsSync(absPath)) {
      fail(1, `Input image not found: ${absPath}`);
    }
    const stat = fs.statSync(absPath);
    if (!stat.isFile()) {
      fail(1, `Input image path is not a file: ${absPath}`);
    }
    totalRawBytes += stat.size;
    if (totalRawBytes > MAX_RAW_UPLOAD_BYTES) {
      fail(1, `Total input image size (${totalRawBytes} bytes) exceeds 30 MiB safe upload limit.`);
    }
    const bytes = fs.readFileSync(absPath);
    const fmt = detectImageFormat(bytes);
    if (!fmt) {
      fail(1, `Input file '${absPath}' is not a valid PNG, WebP, or JPEG image (magic-byte check failed).`);
    }
    loadedImages.push({
      path: absPath,
      filename: path.basename(absPath),
      bytes,
      format: fmt,
      mime: formatToMime(fmt),
    });
  }

  let maskFile = null;
  if (opts.mask) {
    const absMask = path.resolve(opts.mask);
    if (!fs.existsSync(absMask)) {
      fail(1, `Mask file not found: ${absMask}`);
    }
    const stat = fs.statSync(absMask);
    if (!stat.isFile()) {
      fail(1, `Mask path is not a file: ${absMask}`);
    }
    totalRawBytes += stat.size;
    if (totalRawBytes > MAX_RAW_UPLOAD_BYTES) {
      fail(1, `Total input + mask size (${totalRawBytes} bytes) exceeds 30 MiB safe upload limit.`);
    }
    const bytes = fs.readFileSync(absMask);
    const fmt = detectImageFormat(bytes);
    if (fmt !== "png" || !hasPngTransparency(bytes)) {
      fail(1, `Mask file '${absMask}' must be a PNG with an alpha channel or PNG transparency (tRNS).`);
    }
    maskFile = {
      path: absMask,
      filename: path.basename(absMask),
      bytes,
      format: "png",
      mime: "image/png",
    };
  }

  return { loadedImages, maskFile };
}

function precheckTargetPaths(opts, count, defaultExt) {
  const outArg = opts.out;
  if (!outArg) {
    const baseDir = (process.env.IMAGEGEN_OUT_DIR || "").trim()
      ? path.resolve(process.env.IMAGEGEN_OUT_DIR.trim())
      : path.join(os.tmpdir(), "imagegen");
    return { mode: "dir", dir: baseDir, count };
  }

  const resolved = path.resolve(outArg);
  const looksLikeDir = /[\\/]$/.test(outArg) || (fs.existsSync(resolved) && fs.statSync(resolved).isDirectory());
  if (looksLikeDir) {
    return { mode: "dir", dir: resolved, count };
  }

  const parsed = path.parse(resolved);
  const ext = parsed.ext ? parsed.ext.replace(/^\./, "") : defaultExt;
  const targets = [];
  if (count === 1) {
    targets.push(parsed.ext ? resolved : `${resolved}.${ext}`);
  } else {
    for (let idx = 1; idx <= count; idx += 1) {
      targets.push(path.join(parsed.dir, `${parsed.name}-${idx}.${ext}`));
    }
  }

  for (const target of targets) {
    if (!fs.existsSync(target)) continue;
    if (!fs.statSync(target).isFile()) {
      fail(1, `Output target is not a regular file: ${target}`);
    }
    if (!opts.force) {
      fail(1, `Output file already exists: ${target} (pass -Force / --force to overwrite).`);
    }
  }

  return { mode: "explicit", targets, count };
}

async function writeVerifiedImages(buffers, targetPlan, force) {
  if (buffers.length !== targetPlan.count) {
    fail(5, `Expected ${targetPlan.count} images, received ${buffers.length}. No files written.`);
  }
  const writtenPaths = [];
  let totalBytes = 0;
  // Validate the whole batch before touching any destination, including forced replacements.
  const formats = buffers.map((buf, i) => {
    const fmt = detectImageFormat(buf);
    if (!fmt) {
      fail(5, `Upstream response item #${i + 1} failed image magic-byte verification (not a valid PNG, WebP, or JPEG).`);
    }
    const expected = inferFormatFromOutPath(targetPlan.targets?.[i]);
    if (expected && expected !== fmt) {
      fail(5, `Upstream response item #${i + 1} is ${fmt}, but the destination requires ${expected}. No files written.`);
    }
    return fmt;
  });

  const ts = formatTimestamp();
  const rand4 = crypto.randomBytes(2).toString("hex");

  for (let i = 0; i < buffers.length; i += 1) {
    const buf = buffers[i];
    const fmt = formats[i];

    let destPath;
    if (targetPlan.mode === "dir") {
      const ext = extFromFormat(fmt);
      await fsp.mkdir(targetPlan.dir, { recursive: true });
      const suffix = buffers.length > 1 ? `-${i + 1}` : "";
      destPath = path.join(targetPlan.dir, `imagegen-${ts}-${rand4}${suffix}.${ext}`);
      // Ensure uniqueness in temp/auto-dir mode even within same millisecond
      let attempt = 0;
      while (fs.existsSync(destPath)) {
        attempt += 1;
        const extraRand = crypto.randomBytes(2).toString("hex");
        destPath = path.join(targetPlan.dir, `imagegen-${ts}-${extraRand}${suffix}.${ext}`);
        if (attempt > 10) break;
      }
    } else {
      destPath = targetPlan.targets[i];
      await fsp.mkdir(path.dirname(destPath), { recursive: true });
    }

    try {
      const replace = force && targetPlan.mode === "explicit";
      await fsp.writeFile(destPath, buf, { flag: replace ? "w" : "wx" });
    } catch (err) {
      if (err && err.code === "EEXIST") {
        fail(1, `Output file already exists: ${destPath} (pass -Force / --force to overwrite).`);
      }
      fail(1, `Failed to write output file '${destPath}': ${err.message}`);
    }

    writtenPaths.push(destPath);
    totalBytes += buf.length;
  }

  return { writtenPaths, totalBytes, primaryFormat: formats[0] };
}

async function decodeOpenAiImageItem(item, sourceBaseUrl, timeoutMs) {
  if (item && typeof item.b64_json === "string" && item.b64_json.trim()) {
    const cleaned = item.b64_json.trim().replace(/^data:image\/[a-z0-9.+-]+;base64,/i, "");
    return Buffer.from(cleaned, "base64");
  }

  if (item && typeof item.url === "string" && item.url.trim()) {
    const rawUrl = item.url.trim();
    if (rawUrl.startsWith("data:")) {
      const commaIdx = rawUrl.indexOf(",");
      if (commaIdx === -1) {
        fail(5, "Invalid data: URI in image response.");
      }
      const meta = rawUrl.slice(0, commaIdx);
      const dataPart = rawUrl.slice(commaIdx + 1);
      if (/;base64/i.test(meta)) {
        return Buffer.from(dataPart, "base64");
      }
      return Buffer.from(decodeURIComponent(dataPart), "utf8");
    }

    let parsedUrl;
    try {
      parsedUrl = new URL(rawUrl, sourceBaseUrl);
    } catch {
      fail(5, `Invalid image download URL returned by provider: '${rawUrl}'`);
    }

    const sourceOriginUrl = new URL(sourceBaseUrl);
    const allowedPlainHttp = isLoopbackHost(parsedUrl.hostname) && isLoopbackHost(sourceOriginUrl.hostname);
    if (parsedUrl.protocol !== "https:" && !(parsedUrl.protocol === "http:" && allowedPlainHttp)) {
      fail(5, `Refusing insecure image download URL '${parsedUrl.protocol}//${parsedUrl.host}' (only HTTPS or loopback HTTP is permitted).`);
    }
    if (!isLoopbackHost(sourceOriginUrl.hostname) && isLoopbackHost(parsedUrl.hostname)) {
      fail(5, "Refusing SSRF redirect/download from remote provider to local loopback address.");
    }

    let dlRes;
    try {
      dlRes = await sendHttpRequest(parsedUrl, { method: "GET", timeoutMs, maxBytes: MAX_DOWNLOAD_BYTES });
    } catch (err) {
      fail(5, `Failed to download generated image from URL: ${err.message}`);
    }
    if (dlRes.status !== 200) {
      fail(5, `Image URL download failed with HTTP ${dlRes.status}.`);
    }
    return dlRes.buffer;
  }

  fail(5, "Upstream image response item contained neither 'b64_json' nor 'url'.");
}

async function encodeMultipartForm(fields, images, maskFile, imageFieldName, enforce32MiB = true) {
  const form = new FormData();
  for (const [k, v] of Object.entries(fields)) {
    if (v !== undefined && v !== null && v !== "") {
      form.append(k, String(v));
    }
  }
  for (const img of images) {
    form.append(imageFieldName, new Blob([img.bytes], { type: img.mime }), img.filename);
  }
  if (maskFile) {
    form.set("mask", new Blob([maskFile.bytes], { type: "image/png" }), maskFile.filename);
  }
  const wrapped = new Response(form);
  const contentType = wrapped.headers.get("content-type");
  const bodyBuffer = Buffer.from(await wrapped.arrayBuffer());
  if (enforce32MiB && bodyBuffer.length > MAX_BODY_BYTES) {
    fail(1, `Multipart payload (${bodyBuffer.length} bytes) exceeds 32 MiB request body limit.`);
  }
  return { contentType, bodyBuffer };
}

async function runPreflight(ctx, opts) {
  if (ctx.provider === "aerial") {
    const apiKey = resolveAerialApiKey(ctx.cfgDir, { allowCliFallback: true });
    const catalog = await fetchAerialModels(ctx, apiKey);
    if (catalog.genModels.length === 0 && catalog.editModels.length === 0) {
      fail(
        3,
        `Aerial at ${ctx.endpointBase} returned zero models supporting 'image_generation' or 'image_edit'. Run 'aerial login' or 'aerial probe' to verify Copilot image entitlement.`
      );
    }
    if (!apiKey) {
      fail(
        3,
        `Aerial proxy is healthy at ${ctx.aerialOrigin}, but no local API key was found in ${ctx.cfgDir}/api_key or $AERIAL_API_KEY. Run 'aerial key print' or set $AERIAL_API_KEY.`
      );
    }
    const defaultGen = opts.model || (process.env.IMAGEGEN_MODEL || "").trim() || catalog.genModels[0] || "";
    const defaultEdit = opts.model || (process.env.IMAGEGEN_MODEL || "").trim() || catalog.editModels[0] || "";
    emitKv([
      ["PROVIDER", "aerial"],
      ["PROVIDER_STATUS", "READY"],
      ["ENDPOINT_BASE", ctx.endpointBase],
      ["AERIAL_CONFIG_DIR", ctx.cfgDir],
      ["AUTH_PRESENT", "true"],
      ["AVAILABLE_PROVIDERS", ctx.availableProviders.join(",")],
      ["IMAGE_GENERATION_MODELS", catalog.genModels.join(",")],
      ["IMAGE_EDIT_MODELS", catalog.editModels.join(",")],
      ["DEFAULT_GENERATION_MODEL", defaultGen],
      ["DEFAULT_EDIT_MODEL", defaultEdit],
    ]);
    return;
  }

  if (ctx.provider === "openai-compatible") {
    const apiKey = resolveOpenAiApiKey();
    const endpointUrl = parseHttpUrl(ctx.endpointBase);
    const isOfficialOpenAi = endpointUrl.hostname.toLowerCase() === "api.openai.com";
    if (isOfficialOpenAi && !apiKey) {
      fail(3, "Missing API key for OpenAI provider. Set $OPENAI_API_KEY or $IMAGEGEN_API_KEY.");
    }
    const catalog = await fetchOpenAiCompatibleModels(ctx, apiKey);
    const envModel = (opts.model || process.env.IMAGEGEN_MODEL || "").trim();
    if (!envModel && !catalog.genModels.length) {
      fail(3, "No image models found in the OpenAI-compatible catalog. Specify --model if the gateway omits it.");
    }
    const defaultGen = envModel || catalog.genModels[0] || "gpt-image-1";
    const defaultEdit = envModel || catalog.editModels[0] || defaultGen;
    const genList = catalog.genModels.length > 0 ? catalog.genModels : [defaultGen];
    const editList = catalog.editModels.length > 0 ? catalog.editModels : [defaultEdit];

    emitKv([
      ["PROVIDER", "openai-compatible"],
      ["PROVIDER_STATUS", "READY"],
      ["ENDPOINT_BASE", ctx.endpointBase],
      ["AUTH_PRESENT", apiKey ? "true" : "false"],
      ["AVAILABLE_PROVIDERS", ctx.availableProviders.join(",")],
      ["IMAGE_GENERATION_MODELS", genList.join(",")],
      ["IMAGE_EDIT_MODELS", editList.join(",")],
      ["DEFAULT_GENERATION_MODEL", defaultGen],
      ["DEFAULT_EDIT_MODEL", defaultEdit],
    ]);
    return;
  }

  if (ctx.provider === "gemini") {
    const apiKey = resolveGeminiApiKey();
    if (!apiKey) {
      fail(3, "Missing API key for Gemini provider. Set $GEMINI_API_KEY, $GOOGLE_API_KEY, or $IMAGEGEN_API_KEY.");
    }
    const catalog = await fetchGeminiModels(ctx, apiKey);
    const envModel = (opts.model || process.env.IMAGEGEN_MODEL || "").trim();
    if (!envModel && !catalog.genModels.length) {
      fail(3, "No image models found in the Gemini catalog. Verify model access or specify --model.");
    }
    const defaultGen = envModel || catalog.genModels[0] || "gemini-2.5-flash-image";
    const defaultEdit = envModel || catalog.editModels[0] || "gemini-2.5-flash-image";
    const genList = catalog.genModels.length > 0 ? catalog.genModels : [defaultGen];
    const editList = catalog.editModels.length > 0 ? catalog.editModels : [defaultEdit];

    emitKv([
      ["PROVIDER", "gemini"],
      ["PROVIDER_STATUS", "READY"],
      ["ENDPOINT_BASE", ctx.endpointBase],
      ["AUTH_PRESENT", "true"],
      ["AVAILABLE_PROVIDERS", ctx.availableProviders.join(",")],
      ["IMAGE_GENERATION_MODELS", genList.join(",")],
      ["IMAGE_EDIT_MODELS", editList.join(",")],
      ["DEFAULT_GENERATION_MODEL", defaultGen],
      ["DEFAULT_EDIT_MODEL", defaultEdit],
    ]);
  }
}

async function resolveModelForOpenAiStyle(ctx, opts, apiKey, action) {
  const explicitModel = (opts.model || process.env.IMAGEGEN_MODEL || "").trim();
  if (ctx.provider === "aerial") {
    const catalog = await fetchAerialModels(ctx, apiKey);
    const routeModels = action === "edit" ? catalog.editModels : catalog.genModels;
    const routeName = action === "edit" ? "image_edit" : "image_generation";
    if (explicitModel) {
      if (routeModels.length > 0 && !routeModels.includes(explicitModel)) {
        fail(
          3,
          `Model '${explicitModel}' is not advertised for '${routeName}' on Aerial. Available models: ${routeModels.join(", ") || "none"}.`
        );
      }
      return explicitModel;
    }
    if (routeModels.length === 0) {
      fail(
        3,
        `Aerial catalog at ${ctx.endpointBase}/models has no models supporting '${routeName}'. Run 'aerial login' or check account entitlements.`
      );
    }
    return routeModels[0];
  }

  // openai-compatible
  if (explicitModel) return explicitModel;
  const catalog = await fetchOpenAiCompatibleModels(ctx, apiKey, { optional: true });
  const routeModels = action === "edit" ? catalog.editModels : catalog.genModels;
  return routeModels[0] || "gpt-image-1";
}

async function executeOpenAiStyleAction(ctx, opts) {
  const startTime = Date.now();
  const action = opts.action;
  const prompt = resolvePrompt(opts);
  const loadedInputs = action === "edit" ? loadInputImagesAndMask(opts) : null;

  const apiKey =
    ctx.provider === "aerial"
      ? resolveAerialApiKey(ctx.cfgDir, { allowCliFallback: true })
      : resolveOpenAiApiKey();

  if (ctx.provider === "aerial" && !apiKey) {
    fail(3, `No local Aerial API key found in ${ctx.cfgDir}/api_key or $AERIAL_API_KEY. Run 'aerial key print'.`);
  }
  if (ctx.provider === "openai-compatible") {
    const endpointUrl = parseHttpUrl(ctx.endpointBase);
    if (endpointUrl.hostname.toLowerCase() === "api.openai.com" && !apiKey) {
      fail(3, "Missing API key for OpenAI. Set $OPENAI_API_KEY or $IMAGEGEN_API_KEY.");
    }
  }

  const model = await resolveModelForOpenAiStyle(ctx, opts, apiKey, action);
  const params = validateAndNormalizeGenerationParams(opts, model);
  const targetPlan = precheckTargetPaths(opts, params.n, extFromFormat(params.outputFormat));
  const timeoutMs = opts.timeoutSeconds * 1000;

  const authHeaders = {};
  if (apiKey) {
    authHeaders.Authorization = `Bearer ${apiKey}`;
  }

  let res;
  const endpointPath = action === "edit" ? "/images/edits" : "/images/generations";
  const fullUrl = `${ctx.endpointBase}${endpointPath}`;

  if (action === "generate") {
    const payload = {
      model,
      prompt,
      n: params.n,
      output_format: params.outputFormat,
    };
    if (params.size) payload.size = params.size;
    if (params.quality) payload.quality = params.quality;
    if (params.background) payload.background = params.background;
    if (params.outputCompression !== undefined) payload.output_compression = params.outputCompression;

    const jsonBuffer = Buffer.from(JSON.stringify(payload), "utf8");
    if (jsonBuffer.length > MAX_BODY_BYTES) {
      fail(1, `JSON request payload (${jsonBuffer.length} bytes) exceeds 32 MiB limit.`);
    }

    try {
      res = await sendHttpRequest(fullUrl, {
        method: "POST",
        headers: {
          ...authHeaders,
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: jsonBuffer,
        timeoutMs,
      });
    } catch (err) {
      const code = ctx.provider === "aerial" && err.code === "ECONNREFUSED" ? 2 : 5;
      fail(code, `Request to ${fullUrl} failed: ${err.message}`);
    }
  } else {
    // action === "edit"
    const fields = {
      model,
      prompt,
      n: params.n,
      output_format: params.outputFormat,
    };
    if (params.size) fields.size = params.size;
    if (params.quality) fields.quality = params.quality;
    if (params.background) fields.background = params.background;
    if (params.outputCompression !== undefined) fields.output_compression = params.outputCompression;

    const { loadedImages, maskFile } = loadedInputs;
    const primaryFieldName = loadedImages.length === 1 ? "image" : "image[]";
    const encoded = await encodeMultipartForm(fields, loadedImages, maskFile, primaryFieldName, true);

    try {
      res = await sendHttpRequest(fullUrl, {
        method: "POST",
        headers: {
          ...authHeaders,
          "Content-Type": encoded.contentType,
          Accept: "application/json",
        },
        body: encoded.bodyBuffer,
        timeoutMs,
      });
    } catch (err) {
      const code = ctx.provider === "aerial" && err.code === "ECONNREFUSED" ? 2 : 5;
      fail(code, `Edit request to ${fullUrl} failed: ${err.message}`);
    }

    // Automatic fallback from image[] to repeated image on HTTP 400/422 validation errors (not safety/policy!)
    if (loadedImages.length > 1 && (res.status === 400 || res.status === 422)) {
      const errText = res.text();
      const preCheck = classifyUpstreamHttpError(res.status, errText, ctx.provider);
      if (preCheck.exitCode !== 4 && preCheck.exitCode !== 3) {
        const fallbackEncoded = await encodeMultipartForm(fields, loadedImages, maskFile, "image", true);
        try {
          res = await sendHttpRequest(fullUrl, {
            method: "POST",
            headers: {
              ...authHeaders,
              "Content-Type": fallbackEncoded.contentType,
              Accept: "application/json",
            },
            body: fallbackEncoded.bodyBuffer,
            timeoutMs,
          });
        } catch (err) {
          fail(5, `Fallback edit request to ${fullUrl} failed: ${err.message}`);
        }
      }
    }
  }

  if (res.status < 200 || res.status >= 300) {
    const classified = classifyUpstreamHttpError(res.status, res.text(), ctx.provider);
    fail(classified.exitCode, classified.message);
  }

  let bodyJson;
  try {
    bodyJson = res.json();
  } catch {
    fail(5, `Upstream ${ctx.provider} returned invalid JSON on HTTP ${res.status}.`);
  }

  const items = Array.isArray(bodyJson?.data) ? bodyJson.data : [];
  if (items.length === 0) {
    fail(5, `Upstream ${ctx.provider} returned empty data[] array.`);
  }

  const buffers = [];
  // Discard excess results before allocating buffers or downloading image URLs.
  for (const item of items.slice(0, params.n)) {
    const buf = await decodeOpenAiImageItem(item, ctx.endpointBase, timeoutMs);
    buffers.push(buf);
  }

  const written = await writeVerifiedImages(buffers, targetPlan, opts.force);
  const elapsedMs = Date.now() - startTime;

  const kv = [
    ["STATUS", "OK"],
    ["PROVIDER", ctx.provider],
    ["ACTION", action],
    ["ENDPOINT_BASE", ctx.endpointBase],
    ["MODEL", model],
    ["OUTPUT_FORMAT", written.primaryFormat],
    ["IMAGE_COUNT", written.writtenPaths.length],
    ["OUTPUT_FILES", written.writtenPaths.join(";")],
    ["BYTES_WRITTEN", written.totalBytes],
    ["ELAPSED_MS", elapsedMs],
  ];
  if (params.size) kv.push(["SIZE", params.size]);
  if (params.quality) kv.push(["QUALITY", params.quality]);
  if (params.background) kv.push(["BACKGROUND", params.background]);
  if (bodyJson?.usage?.total_tokens !== undefined) {
    kv.push(["USAGE_TOTAL_TOKENS", bodyJson.usage.total_tokens]);
  }
  emitKv(kv);
}

function sizeToAspectRatio(sizeStr) {
  if (!sizeStr || sizeStr === "auto") return "";
  const m = /^(\d+)x(\d+)$/i.exec(sizeStr);
  if (!m) return "";
  const w = Number.parseInt(m[1], 10);
  const h = Number.parseInt(m[2], 10);
  if (w === h) return "1:1";
  const ratio = w / h;
  if (Math.abs(ratio - 16 / 9) < 0.08) return "16:9";
  if (Math.abs(ratio - 9 / 16) < 0.08) return "9:16";
  if (Math.abs(ratio - 4 / 3) < 0.08) return "4:3";
  if (Math.abs(ratio - 3 / 2) < 0.08) return "3:2";
  if (Math.abs(ratio - 2 / 3) < 0.08) return "2:3";
  if (Math.abs(ratio - 3 / 4) < 0.08) return "3:4";
  return "";
}

async function executeGeminiAction(ctx, opts) {
  const startTime = Date.now();
  const action = opts.action;
  const prompt = resolvePrompt(opts);
  const loadedInputs = action === "edit" ? loadInputImagesAndMask(opts) : null;

  const apiKey = resolveGeminiApiKey();
  if (!apiKey) {
    fail(3, "Missing API key for Gemini provider. Set $GEMINI_API_KEY, $GOOGLE_API_KEY, or $IMAGEGEN_API_KEY.");
  }

  const rawModel = (opts.model || process.env.IMAGEGEN_MODEL || "gemini-2.5-flash-image").trim();
  const model = rawModel.replace(/^models\//, "");
  const params = validateAndNormalizeGenerationParams(opts, model);
  const targetPlan = precheckTargetPaths(opts, params.n, extFromFormat(params.outputFormat));
  const timeoutMs = opts.timeoutSeconds * 1000;

  const isImagenPredict = /^imagen-/i.test(model);
  if (isImagenPredict && action === "edit") {
    fail(1, `Model '${model}' uses Imagen ':predict' generation endpoint; for image editing on Gemini use 'gemini-2.5-flash-image' or 'gemini-3-pro-image-preview'.`);
  }

  const buffers = [];

  if (isImagenPredict) {
    const predictUrl = `${ctx.endpointBase}/models/${encodeURIComponent(model)}:predict`;
    const parameters = {
      sampleCount: params.n,
      outputOptions: {
        mimeType: formatToMime(params.outputFormat),
      },
    };
    const ar = sizeToAspectRatio(params.size);
    if (ar) parameters.aspectRatio = ar;

    const reqBody = Buffer.from(
      JSON.stringify({
        instances: [{ prompt }],
        parameters,
      }),
      "utf8"
    );

    let res;
    try {
      res = await sendHttpRequest(predictUrl, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Accept: "application/json",
          "x-goog-api-key": apiKey,
        },
        body: reqBody,
        timeoutMs,
      });
    } catch (err) {
      fail(5, `Gemini Imagen request failed: ${err.message}`);
    }

    if (res.status < 200 || res.status >= 300) {
      const classified = classifyUpstreamHttpError(res.status, res.text(), "gemini");
      fail(classified.exitCode, classified.message);
    }

    let payload;
    try {
      payload = res.json();
    } catch {
      fail(5, `Gemini Imagen returned invalid JSON on HTTP ${res.status}.`);
    }

    const predictions = Array.isArray(payload?.predictions) ? payload.predictions : [];
    for (const pred of predictions) {
      if (buffers.length >= params.n) break;
      const b64 = pred?.bytesBase64Encoded || pred?.b64_json;
      if (typeof b64 === "string" && b64.trim()) {
        buffers.push(Buffer.from(b64.trim(), "base64"));
      }
    }
    if (buffers.length < params.n && predictions.some((p) => p?.raiFilteredReason)) {
      fail(4, `Gemini Imagen filtered the output for safety: ${predictions.map((p) => p?.raiFilteredReason).filter(Boolean).join("; ")}`);
    }
  } else {
    // Gemini generateContent multimodal image generation / editing
    const genUrl = `${ctx.endpointBase}/models/${encodeURIComponent(model)}:generateContent`;
    const parts = [];
    if (action === "edit" && loadedInputs) {
      for (const img of loadedInputs.loadedImages) {
        parts.push({
          inlineData: {
            mimeType: img.mime,
            data: img.bytes.toString("base64"),
          },
        });
      }
      if (loadedInputs.maskFile) {
        parts.push({
          inlineData: {
            mimeType: "image/png",
            data: loadedInputs.maskFile.bytes.toString("base64"),
          },
        });
      }
    }
    parts.push({ text: prompt });

    const generationConfig = {
      responseModalities: ["TEXT", "IMAGE"],
    };
    const ar = sizeToAspectRatio(params.size);
    if (ar) {
      generationConfig.imageConfig = { aspectRatio: ar };
    }

    const reqBody = Buffer.from(
      JSON.stringify({
        contents: [{ role: "user", parts }],
        generationConfig,
      }),
      "utf8"
    );
    if (reqBody.length > MAX_BODY_BYTES) {
      fail(1, `Gemini request payload (${reqBody.length} bytes) exceeds 32 MiB limit.`);
    }

    const iterations = params.n;
    for (let iter = 0; iter < iterations; iter += 1) {
      let res;
      try {
        res = await sendHttpRequest(genUrl, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Accept: "application/json",
            "x-goog-api-key": apiKey,
          },
          body: reqBody,
          timeoutMs,
        });
      } catch (err) {
        fail(5, `Gemini generateContent request failed: ${err.message}`);
      }

      if (res.status < 200 || res.status >= 300) {
        const classified = classifyUpstreamHttpError(res.status, res.text(), "gemini");
        fail(classified.exitCode, classified.message);
      }

      let payload;
      try {
        payload = res.json();
      } catch {
        fail(5, `Gemini generateContent returned invalid JSON on HTTP ${res.status}.`);
      }

      const blockReason = payload?.promptFeedback?.blockReason;
      if (blockReason) {
        fail(4, `Gemini blocked prompt (${blockReason}). Do not blind-retry; revise the prompt or input image.`);
      }

      const candidates = Array.isArray(payload?.candidates) ? payload.candidates : [];
      let foundInIter = 0;
      for (const cand of candidates) {
        const finishReason = String(cand?.finishReason || "");
        if (/SAFETY|IMAGE_SAFETY|PROHIBITED_CONTENT|BLOCKLIST|RECITATION/i.test(finishReason)) {
          fail(4, `Gemini candidate blocked by safety filter (${finishReason}). Revise the prompt or input image.`);
        }
        const candParts = Array.isArray(cand?.content?.parts) ? cand.content.parts : [];
        for (const part of candParts) {
          if (buffers.length >= params.n) break;
          const inline = part?.inlineData || part?.inline_data;
          if (inline && typeof inline.data === "string" && inline.data.trim()) {
            buffers.push(Buffer.from(inline.data.trim(), "base64"));
            foundInIter += 1;
          }
        }
      }

      if (foundInIter === 0) {
        fail(5, "Gemini generateContent returned no inlineData image parts in candidates.");
      }
      if (buffers.length >= params.n) break;
    }
  }

  const written = await writeVerifiedImages(buffers, targetPlan, opts.force);
  const elapsedMs = Date.now() - startTime;

  const kv = [
    ["STATUS", "OK"],
    ["PROVIDER", "gemini"],
    ["ACTION", action],
    ["ENDPOINT_BASE", ctx.endpointBase],
    ["MODEL", model],
    ["OUTPUT_FORMAT", written.primaryFormat],
    ["IMAGE_COUNT", written.writtenPaths.length],
    ["OUTPUT_FILES", written.writtenPaths.join(";")],
    ["BYTES_WRITTEN", written.totalBytes],
    ["ELAPSED_MS", elapsedMs],
  ];
  if (params.size) kv.push(["SIZE", params.size]);
  emitKv(kv);
}

async function main() {
  const opts = parseCliArgs(process.argv.slice(2));
  const ctx = await resolveProvider(opts);

  if (opts.action === "preflight") {
    await runPreflight(ctx, opts);
    return;
  }

  if (ctx.provider === "gemini") {
    await executeGeminiAction(ctx, opts);
  } else {
    await executeOpenAiStyleAction(ctx, opts);
  }
}

main().catch((err) => {
  fail(5, `Unhandled runtime error: ${err?.message || String(err)}`);
});
