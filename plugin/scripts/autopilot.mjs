import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const CONFIG_PATH = path.join(os.homedir(), ".agy-desktop", "autopilot.json");
export const DEFAULT_MODEL = "gemini-helium";
export const DEFAULT_THINKING_LEVEL = "low";
export const DEFAULT_API_BASE = "https://generativelanguage.googleapis.com";

const SYSTEM_INSTRUCTION = [
  "You are AgyDesktop Autopilot controlling a macOS desktop via the desktop computer_use tool.",
  "Coordinates are normalized 0-1000 relative to the latest screenshot.",
  "Rules:",
  "- Use the custom open_app tool to launch or switch macOS applications quickly instead of hunting Spotlight or the Dock.",
  "- On macOS use 'Command' (not 'Control') for copy/paste/select-all/new-window/close/spotlight shortcuts via hotkey.",
  "- Call yield_to_user BEFORE sending emails/messages/posts/comments, deleting files, making payments, changing security settings, or entering credentials, OR whenever the user asks you to stop before publishing/submitting.",
  "- When the user's goal is completely achieved and verified in the screenshot, stop calling tools and reply with a concise factual summary."
].join("\n");

const MODIFIER_MAP = new Map([
  ["cmd", "cmd"],
  ["command", "cmd"],
  ["command_l", "cmd"],
  ["command_r", "cmd"],
  ["meta", "cmd"],
  ["meta_l", "cmd"],
  ["meta_r", "cmd"],
  ["super", "cmd"],
  ["super_l", "cmd"],
  ["super_r", "cmd"],
  ["win", "cmd"],
  ["⌘", "cmd"],
  ["ctrl", "ctrl"],
  ["control", "ctrl"],
  ["control_l", "ctrl"],
  ["control_r", "ctrl"],
  ["^", "ctrl"],
  ["opt", "opt"],
  ["option", "opt"],
  ["option_l", "opt"],
  ["option_r", "opt"],
  ["alt", "opt"],
  ["alt_l", "opt"],
  ["alt_r", "opt"],
  ["⌥", "opt"],
  ["shift", "shift"],
  ["shift_l", "shift"],
  ["shift_r", "shift"],
  ["⇧", "shift"],
  ["fn", "fn"]
]);

const SPECIAL_KEY_MAP = new Map([
  ["return", "return"],
  ["enter", "return"],
  ["kp_enter", "return"],
  ["escape", "escape"],
  ["esc", "escape"],
  ["backspace", "backspace"],
  ["back_space", "backspace"],
  ["delete", "forward_delete"],
  ["del", "forward_delete"],
  ["forward_delete", "forward_delete"],
  ["forwarddelete", "forward_delete"],
  ["tab", "tab"],
  ["iso_left_tab", "tab"],
  ["space", "space"],
  ["spacebar", "space"],
  [" ", "space"],
  ["up", "up"],
  ["arrowup", "up"],
  ["arrow_up", "up"],
  ["down", "down"],
  ["arrowdown", "down"],
  ["arrow_down", "down"],
  ["left", "left"],
  ["arrowleft", "left"],
  ["arrow_left", "left"],
  ["right", "right"],
  ["arrowright", "right"],
  ["arrow_right", "right"],
  ["home", "home"],
  ["end", "end"],
  ["pageup", "page_up"],
  ["page_up", "page_up"],
  ["prior", "page_up"],
  ["pagedown", "page_down"],
  ["page_down", "page_down"],
  ["next", "page_down"],
  ["plus", "="],
  ["minus", "-"],
  ["equal", "="],
  ["comma", ","],
  ["period", "."],
  ["slash", "/"],
  ["backslash", "\\"],
  ["semicolon", ";"],
  ["apostrophe", "'"],
  ["grave", "`"],
  ["bracketleft", "["],
  ["bracketright", "]"]
]);

export function normalizeSingleKey(rawKey) {
  const s = String(rawKey ?? "").trim();
  if (!s) return "";
  const lower = s.toLowerCase();
  if (SPECIAL_KEY_MAP.has(lower)) return SPECIAL_KEY_MAP.get(lower);
  if (MODIFIER_MAP.has(lower)) return MODIFIER_MAP.get(lower);
  if (/^f([1-9]|1[0-9]|20)$/i.test(lower)) return lower;
  if (s.length === 1) return lower;
  return lower;
}

export function normalizeHotkey(keys) {
  const list = Array.isArray(keys) ? keys : String(keys ?? "").split("+");
  const modifiers = [];
  let key = "";
  for (const item of list) {
    const trimmed = String(item ?? "").trim();
    if (!trimmed) continue;
    const lower = trimmed.toLowerCase();
    if (MODIFIER_MAP.has(lower)) {
      const mod = MODIFIER_MAP.get(lower);
      if (!modifiers.includes(mod)) modifiers.push(mod);
    } else {
      key = normalizeSingleKey(trimmed);
    }
  }
  return { key, modifiers };
}

function finiteNumber(value, fallback) {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

function readConfigFile() {
  try {
    if (!fs.existsSync(CONFIG_PATH)) return { config: {}, error: null };
    const raw = fs.readFileSync(CONFIG_PATH, "utf8");
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return { config: {}, error: "Config file must contain a JSON object" };
    }
    return { config: parsed, error: null };
  } catch (err) {
    return { config: {}, error: err instanceof Error ? err.message : String(err) };
  }
}

export function loadAutopilotConfig() {
  const { config: fileCfg, error: configError } = readConfigFile();
  const envKey = process.env.GEMINI_API_KEY || process.env.GOOGLE_API_KEY || "";
  const fileKey = typeof fileCfg.api_key === "string" ? fileCfg.api_key.trim() : "";
  const apiKey = envKey || fileKey;
  const source = envKey ? "env" : (fileKey ? "config_file" : "none");
  const model = typeof fileCfg.model === "string" && fileCfg.model.trim()
    ? fileCfg.model.trim()
    : DEFAULT_MODEL;
  const thinkingLevel = typeof fileCfg.thinking_level === "string" && fileCfg.thinking_level.trim()
    ? fileCfg.thinking_level.trim()
    : DEFAULT_THINKING_LEVEL;
  const rawBase = typeof fileCfg.api_base === "string" && fileCfg.api_base.trim()
    ? fileCfg.api_base.trim()
    : DEFAULT_API_BASE;
  const apiBase = rawBase.replace(/\/+$/, "").replace(/\/v1(beta)?$/, "");

  const executionModeRaw = typeof fileCfg.execution_mode === "string"
    ? fileCfg.execution_mode.trim().toLowerCase()
    : "";
  const executionMode = (executionModeRaw === "agy" || executionModeRaw === "api")
    ? executionModeRaw
    : (apiKey ? "api" : "agy");

  return {
    apiKey,
    source,
    model,
    thinkingLevel,
    apiBase,
    executionMode,
    configPath: CONFIG_PATH,
    configError
  };
}

export function getAutopilotStatus() {
  const cfg = loadAutopilotConfig();
  const status = {
    configured: Boolean(cfg.apiKey),
    source: cfg.source,
    execution_mode: cfg.executionMode,
    default_model: cfg.model,
    default_thinking_level: cfg.thinkingLevel,
    config_path: cfg.configPath
  };
  if (cfg.configError) {
    status.config_error = cfg.configError;
  }
  return status;
}

function buildTools() {
  return [
    {
      type: "computer_use",
      environment: "desktop",
      enable_prompt_injection_detection: true
    },
    {
      type: "function",
      name: "open_app",
      description: "Launch or activate a macOS application by name or bundle ID.",
      parameters: {
        type: "object",
        properties: {
          app: {
            type: "string",
            description: "Application name (e.g. 'WeChat', 'Calculator', 'Safari') or bundle ID."
          }
        },
        required: ["app"]
      }
    },
    {
      type: "function",
      name: "yield_to_user",
      description: "Stop and hand control back to the human user for confirmation, login, 2FA, captcha, or before irreversible/external actions.",
      parameters: {
        type: "object",
        properties: {
          reason: {
            type: "string",
            description: "Concise reason explaining what the user needs to confirm or do."
          }
        },
        required: ["reason"]
      }
    }
  ];
}

function denormalizePoint(x, y, bounds) {
  const nx = Math.max(0, Math.min(1000, finiteNumber(x, 0)));
  const ny = Math.max(0, Math.min(1000, finiteNumber(y, 0)));
  return {
    x: bounds.x + (nx / 1000) * bounds.width,
    y: bounds.y + (ny / 1000) * bounds.height
  };
}

function extractOutputText(interaction) {
  if (typeof interaction?.output_text === "string" && interaction.output_text.trim()) {
    return interaction.output_text.trim();
  }
  const chunks = [];
  for (const step of interaction?.steps ?? []) {
    if (step?.type !== "model_output") continue;
    for (const block of step?.content ?? []) {
      if (block?.type === "text" && typeof block.text === "string") {
        chunks.push(block.text);
      }
    }
  }
  return chunks.join(" ").trim();
}

function extractFunctionCalls(interaction) {
  const calls = [];
  for (const step of interaction?.steps ?? []) {
    if (step?.type === "function_call") {
      calls.push({
        id: step.id || step.call_id || `call_${calls.length + 1}`,
        name: step.name,
        arguments: step.arguments && typeof step.arguments === "object" ? step.arguments : {}
      });
    }
  }
  return calls;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function isPausedError(resp) {
  return Boolean(resp && !resp.ok && resp.error && resp.error.code === "paused");
}

function isWindowNotFound(resp) {
  return Boolean(resp && !resp.ok && resp.error && resp.error.code === "window_not_found");
}

async function callGeminiInteractions({ apiBase, apiKey, body, timeoutMs }) {
  const url = `${apiBase}/v1/interactions`;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), Math.max(5000, timeoutMs));
    try {
      const resp = await fetch(url, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "x-goog-api-key": apiKey
        },
        body: JSON.stringify(body),
        signal: controller.signal
      });
      const text = await resp.text();
      let json = null;
      try {
        json = text ? JSON.parse(text) : null;
      } catch {
        json = null;
      }
      if (!resp.ok) {
        if (resp.status === 503 && attempt === 0) {
          await sleep(600);
          continue;
        }
        const errMsg = json?.error?.message || json?.message || text.slice(0, 300) || `HTTP ${resp.status}`;
        const err = new Error(`Gemini Interactions API error (${resp.status}): ${errMsg}`);
        err.code = `gemini_http_${resp.status}`;
        throw err;
      }
      if (!json || typeof json !== "object") {
        const parseErr = new Error(`Gemini Interactions API returned non-JSON HTTP ${resp.status} body: ${text.slice(0, 200)}`);
        parseErr.code = "gemini_invalid_response";
        throw parseErr;
      }
      return json;
    } catch (err) {
      if (err && err.name === "AbortError") {
        const timeoutErr = new Error(`Gemini Interactions API timeout after ${timeoutMs}ms`);
        timeoutErr.code = "timeout";
        throw timeoutErr;
      }
      throw err;
    } finally {
      clearTimeout(timer);
    }
  }
}

async function checkPausedState(callDaemon, state) {
  const st = await callDaemon("status", {}, 5000);
  if (st && st.ok && st.result?.paused) {
    state.didPause = true;
    const err = new Error(st.result.pause_reason || "Paused");
    err.code = "paused";
    err.pauseReason = st.result.pause_reason || "Paused";
    throw err;
  }
}

async function captureFrame(callDaemon, state) {
  await checkPausedState(callDaemon, state);

  if (state.scope !== "display" && (state.windowId || state.app)) {
    const winParams = {
      include_popups: true,
      max_dimension: 1024,
      format: "png",
      grid: false,
      annotate: false,
      return_image: true,
      check_paused: true
    };
    if (state.windowId) winParams.window_id = state.windowId;
    else if (state.app) winParams.app = state.app;

    const resp = await callDaemon("screenshot", winParams, 15000);
    if (resp.ok && resp.result) {
      await checkPausedState(callDaemon, state);
      return resp.result;
    }
    if (isPausedError(resp)) {
      state.didPause = true;
      const err = new Error(resp.error.message || "Paused");
      err.code = "paused";
      err.pauseReason = resp.error.message;
      throw err;
    }
    if (!isWindowNotFound(resp)) {
      throw new Error(resp?.error?.message || "Window screenshot failed");
    }
  }

  const dispResp = await callDaemon("screenshot", {
    display: 0,
    max_dimension: 1280,
    format: "png",
    grid: false,
    annotate: false,
    return_image: true,
    check_paused: true
  }, 15000);

  if (isPausedError(dispResp)) {
    state.didPause = true;
    const err = new Error(dispResp.error.message || "Paused");
    err.code = "paused";
    err.pauseReason = dispResp.error.message;
    throw err;
  }
  if (!dispResp.ok || !dispResp.result) {
    throw new Error(dispResp?.error?.message || "Display screenshot failed");
  }
  await checkPausedState(callDaemon, state);
  return dispResp.result;
}

async function executeDesktopCall(callDaemon, name, args, state) {
  const bounds = state.lastCaptureBounds;
  let resp = null;
  let resultMeta = { ok: true };

  switch (name) {
    case "click": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("click", {
        x: pt.x, y: pt.y, coord_space: "global", button: "left", count: 1, mode: "foreground", restore_cursor: false
      }, 15000);
      break;
    }
    case "double_click": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("click", {
        x: pt.x, y: pt.y, coord_space: "global", button: "left", count: 2, mode: "foreground", restore_cursor: false
      }, 15000);
      break;
    }
    case "triple_click": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("click", {
        x: pt.x, y: pt.y, coord_space: "global", button: "left", count: 3, mode: "foreground", restore_cursor: false
      }, 15000);
      break;
    }
    case "middle_click": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("click", {
        x: pt.x, y: pt.y, coord_space: "global", button: "middle", count: 1, mode: "foreground", restore_cursor: false
      }, 15000);
      break;
    }
    case "right_click": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("click", {
        x: pt.x, y: pt.y, coord_space: "global", button: "right", count: 1, mode: "foreground", restore_cursor: false
      }, 15000);
      break;
    }
    case "long_press": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      const seconds = finiteNumber(args.seconds, 1.2);
      const holdMs = Math.max(200, Math.min(5000, Math.round(seconds * 1000)));
      state.didMoveMouse = true;
      resp = await callDaemon("click", {
        x: pt.x, y: pt.y, coord_space: "global", button: "left", count: 1, mode: "foreground", restore_cursor: false, hold_ms: holdMs
      }, 15000);
      break;
    }
    case "move": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("hover", {
        x: pt.x, y: pt.y, coord_space: "global"
      }, 15000);
      break;
    }
    case "mouse_down": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      const button = args.button || "left";
      state.didMoveMouse = true;
      resp = await callDaemon("mouse_down", {
        x: pt.x, y: pt.y, coord_space: "global", button
      }, 15000);
      if (resp && resp.ok) {
        state.heldButtons.set(button, { x: pt.x, y: pt.y });
      }
      break;
    }
    case "mouse_up": {
      const pt = denormalizePoint(args.x, args.y, bounds);
      const button = args.button || "left";
      state.didMoveMouse = true;
      resp = await callDaemon("mouse_up", {
        x: pt.x, y: pt.y, coord_space: "global", button
      }, 15000);
      if (resp && resp.ok) {
        state.heldButtons.delete(button);
      }
      break;
    }
    case "type": {
      if (args.x !== undefined && args.y !== undefined) {
        const pt = denormalizePoint(args.x, args.y, bounds);
        state.didMoveMouse = true;
        const clk = await callDaemon("click", {
          x: pt.x, y: pt.y, coord_space: "global", button: "left", count: 1, mode: "foreground", restore_cursor: false
        }, 15000);
        if (isPausedError(clk)) {
          state.didPause = true;
          return { paused: true, pauseReason: clk.error.message };
        }
        if (!clk.ok) return { error: clk.error?.message || "Click before type failed" };
        await sleep(40);
      }
      resp = await callDaemon("type_text", {
        text: String(args.text ?? ""),
        clear: Boolean(args.clear),
        press_enter: Boolean(args.press_enter),
        method: "auto"
      }, 15000);
      break;
    }
    case "drag_and_drop": {
      const p1 = denormalizePoint(args.start_x, args.start_y, bounds);
      const p2 = denormalizePoint(args.end_x, args.end_y, bounds);
      state.didMoveMouse = true;
      resp = await callDaemon("drag", {
        from_x: p1.x, from_y: p1.y, to_x: p2.x, to_y: p2.y, coord_space: "global", duration_ms: 260, restore_cursor: false
      }, 20000);
      break;
    }
    case "scroll": {
      const pt = (args.x !== undefined && args.y !== undefined)
        ? denormalizePoint(args.x, args.y, bounds)
        : null;
      const mag = Math.max(20, Math.min(1500, finiteNumber(args.magnitude_in_pixels, 300)));
      const dir = String(args.direction || "down").toLowerCase();
      let dx = 0;
      let dy = 0;
      if (dir === "down") dy = -mag;
      else if (dir === "up") dy = mag;
      else if (dir === "right") dx = -mag;
      else if (dir === "left") dx = mag;
      const scrollParams = { dx, dy, restore_cursor: false };
      if (pt) {
        state.didMoveMouse = true;
        scrollParams.x = pt.x;
        scrollParams.y = pt.y;
        scrollParams.coord_space = "global";
      }
      resp = await callDaemon("scroll", scrollParams, 15000);
      break;
    }
    case "press_key": {
      const key = normalizeSingleKey(args.key);
      resp = await callDaemon("press_key", { key }, 15000);
      break;
    }
    case "key_down": {
      const key = normalizeSingleKey(args.key);
      resp = await callDaemon("key_down", { key }, 15000);
      if (resp && resp.ok && key) {
        state.heldKeys.add(key);
      }
      break;
    }
    case "key_up": {
      const key = normalizeSingleKey(args.key);
      resp = await callDaemon("key_up", { key }, 15000);
      if (resp && resp.ok && key) {
        state.heldKeys.delete(key);
      }
      break;
    }
    case "hotkey": {
      const { key, modifiers } = normalizeHotkey(args.keys);
      if (!key) {
        return { error: `Could not normalize hotkey: ${JSON.stringify(args.keys)}` };
      }
      resp = await callDaemon("press_key", { key, modifiers }, 15000);
      break;
    }
    case "wait": {
      const ms = Math.max(50, Math.min(5000, Math.round(finiteNumber(args.seconds, 1) * 1000)));
      await sleep(ms);
      resultMeta = { ok: true, waited_ms: ms };
      return resultMeta;
    }
    case "take_screenshot": {
      resultMeta = { ok: true, screenshot_captured: true };
      return resultMeta;
    }
    case "open_app": {
      const appName = String(args.app ?? "").trim();
      resp = await callDaemon("open_app", { app: appName, activate: true }, 15000);
      if (resp.ok) {
        state.app = appName;
        state.windowId = null;
        await sleep(300);
      }
      break;
    }
    default:
      return { error: `Unsupported autopilot action: ${name}` };
  }

  if (isPausedError(resp)) {
    state.didPause = true;
    return { paused: true, pauseReason: resp.error.message };
  }
  if (!resp || !resp.ok) {
    return { error: resp?.error?.message || `Action '${name}' failed` };
  }
  return resp.result || resultMeta;
}

export async function runAutopilot(params = {}, callDaemon) {
  const cfg = loadAutopilotConfig();
  if (!cfg.apiKey) {
    return {
      status: "not_configured",
      error: `Gemini API key not found. Set GEMINI_API_KEY env var or create ${CONFIG_PATH} with {"api_key":"...","model":"${DEFAULT_MODEL}"} (chmod 600).`,
      autopilot: getAutopilotStatus()
    };
  }

  const goal = String(params.goal ?? "").trim();
  const isResume = Boolean(params.resume_interaction_id && params.approve_call_id && params.pending_call);
  if (!goal && !isResume) {
    return { status: "error", error: "'goal' is required" };
  }

  const model = String(params.model || cfg.model || DEFAULT_MODEL).trim();
  const thinkingLevel = String(params.thinking_level || cfg.thinkingLevel || DEFAULT_THINKING_LEVEL).trim();
  const maxSteps = Math.max(1, Math.min(40, Math.floor(finiteNumber(params.max_steps, 15))));
  const timeoutSec = Math.max(10, Math.min(240, finiteNumber(params.timeout_sec, 90)));
  const deadline = Date.now() + timeoutSec * 1000;

  const pendingMeta = isResume && params.pending_call && typeof params.pending_call === "object"
    ? params.pending_call
    : {};
  const state = {
    app: params.app ? String(params.app).trim() : (pendingMeta.app ? String(pendingMeta.app).trim() : null),
    windowId: params.window_id ? Number(params.window_id) : (pendingMeta.window_id ? Number(pendingMeta.window_id) : null),
    scope: params.scope || pendingMeta.scope || "auto",
    lastCaptureBounds: null,
    lastScreenshotPath: null,
    didMoveMouse: false,
    didPause: false,
    heldButtons: new Map(),
    heldKeys: new Set()
  };

  const trace = [];
  let stepsExecuted = 0;
  let interactionId = params.resume_interaction_id || null;
  let savedCursor = null;

  try {
    // Check live daemon status first (paused/permissions)
    const statusResp = await callDaemon("status", {}, 10000);
    if (!statusResp.ok) {
      return { status: "error", error: statusResp?.error?.message || "AgyDesktop daemon unavailable" };
    }
    const dStatus = statusResp.result;
    if (dStatus.paused) {
      return { status: "paused", pause_reason: dStatus.pause_reason || "Paused", steps_executed: 0, trace };
    }
    if (!dStatus.accessibility_granted || !dStatus.screen_recording_granted) {
      return {
        status: "permission_required",
        accessibility_granted: dStatus.accessibility_granted,
        screen_recording_granted: dStatus.screen_recording_granted,
        error: "Accessibility and Screen Recording permissions must be enabled in AgyDesktop."
      };
    }

    // Save human cursor once at start
    const curResp = await callDaemon("cursor_get", {}, 5000);
    if (curResp.ok && curResp.result) {
      savedCursor = { x: curResp.result.x, y: curResp.result.y };
    }

    // Focus/open initial app if specified on a fresh run
    if (!isResume && state.app) {
      await callDaemon("open_app", { app: state.app, activate: true }, 15000);
      await sleep(180);
    } else if (!isResume && state.windowId) {
      await callDaemon("focus_window", { window_id: state.windowId }, 15000);
      await sleep(100);
    }

    let nextInput;
    if (isResume) {
      const approved = params.pending_call;
      const callArgs = approved.arguments && typeof approved.arguments === "object" ? approved.arguments : {};
      // Capture current bounds before executing approved coordinate action
      const preShot = await captureFrame(callDaemon, state);
      state.lastCaptureBounds = preShot.capture_bounds;
      state.lastScreenshotPath = preShot.path;

      const intent = callArgs.intent || approved.name;
      await callDaemon("hud_status", { text: `API · [resume] ${String(intent).slice(0, 32)}` }, 5000);
      const execOut = await executeDesktopCall(callDaemon, approved.name, callArgs, state);
      if (execOut.paused) {
        return {
          status: "paused",
          pause_reason: execOut.pauseReason,
          interaction_id: interactionId,
          steps_executed: stepsExecuted,
          trace,
          last_screenshot_path: state.lastScreenshotPath
        };
      }
      stepsExecuted += 1;
      trace.push({ step: stepsExecuted, name: approved.name, intent, approved: true, result: execOut });
      await sleep(120);

      const postShot = await captureFrame(callDaemon, state);
      state.lastCaptureBounds = postShot.capture_bounds;
      state.lastScreenshotPath = postShot.path;

      nextInput = [
        {
          type: "function_result",
          name: approved.name,
          call_id: params.approve_call_id,
          result: [
            {
              type: "text",
              text: JSON.stringify({ ...execOut, safety_acknowledgement: true })
            },
            {
              type: "image",
              data: postShot.base64_jpeg,
              mime_type: "image/png"
            }
          ]
        }
      ];
    } else {
      const initialShot = await captureFrame(callDaemon, state);
      state.lastCaptureBounds = initialShot.capture_bounds;
      state.lastScreenshotPath = initialShot.path;
      nextInput = [
        { type: "text", text: goal },
        { type: "image", data: initialShot.base64_jpeg, mime_type: "image/png" }
      ];
    }

    const tools = buildTools();
    let interaction;

    while (stepsExecuted < maxSteps) {
      const remainingMs = deadline - Date.now();
      if (remainingMs <= 1000) {
        return {
          status: "timeout",
          interaction_id: interactionId,
          steps_executed: stepsExecuted,
          trace,
          last_screenshot_path: state.lastScreenshotPath
        };
      }

      const body = {
        model,
        system_instruction: SYSTEM_INSTRUCTION,
        input: nextInput,
        tools,
        generation_config: { thinking_level: thinkingLevel }
      };
      if (interactionId) {
        body.previous_interaction_id = interactionId;
      }

      await checkPausedState(callDaemon, state);

      interaction = await callGeminiInteractions({
        apiBase: cfg.apiBase,
        apiKey: cfg.apiKey,
        body,
        timeoutMs: Math.min(35000, remainingMs)
      });
      interactionId = interaction.id || interactionId;

      const calls = extractFunctionCalls(interaction);
      if (calls.length === 0) {
        return {
          status: "completed",
          summary: extractOutputText(interaction) || "Task completed.",
          interaction_id: interactionId,
          model,
          steps_executed: stepsExecuted,
          trace,
          last_screenshot_path: state.lastScreenshotPath
        };
      }

      const callResults = [];
      for (const call of calls) {
        if (stepsExecuted >= maxSteps) break;
        const args = call.arguments || {};
        const intent = args.intent || call.name;

        // Built-in yield_to_user tool
        if (call.name === "yield_to_user") {
          return {
            status: "needs_user",
            reason: args.reason || "User action required.",
            interaction_id: interactionId,
            model,
            steps_executed: stepsExecuted,
            trace,
            last_screenshot_path: state.lastScreenshotPath
          };
        }

        // Gemini safety_decision gate
        const safety = args.safety_decision;
        if (safety && safety.decision === "require_confirmation") {
          return {
            status: "needs_confirmation",
            explanation: safety.explanation || "Model requested user confirmation before continuing.",
            interaction_id: interactionId,
            pending_call: {
              call_id: call.id,
              name: call.name,
              arguments: args,
              scope: state.scope,
              app: state.app,
              window_id: state.windowId,
              capture_bounds: state.lastCaptureBounds
            },
            model,
            steps_executed: stepsExecuted,
            trace,
            last_screenshot_path: state.lastScreenshotPath
          };
        }

        stepsExecuted += 1;
        await callDaemon("hud_status", { text: `API · [${stepsExecuted}/${maxSteps}] ${String(intent).slice(0, 32)}` }, 5000);

        const execOut = await executeDesktopCall(callDaemon, call.name, args, state);
        if (execOut.paused) {
          return {
            status: "paused",
            pause_reason: execOut.pauseReason,
            interaction_id: interactionId,
            model,
            steps_executed: stepsExecuted,
            trace,
            last_screenshot_path: state.lastScreenshotPath
          };
        }

        trace.push({ step: stepsExecuted, name: call.name, intent, result: execOut });
        callResults.push({ call, result: execOut });
      }

      // Capture one fresh frame after the turn's actions
      if (calls.some((c) => c.name !== "wait")) {
        await sleep(100);
      }
      const shot = await captureFrame(callDaemon, state);
      state.lastCaptureBounds = shot.capture_bounds;
      state.lastScreenshotPath = shot.path;

      nextInput = callResults.map(({ call, result }, idx) => {
        const items = [{ type: "text", text: JSON.stringify(result) }];
        // Attach the fresh screenshot once (on the last result of the turn) to avoid duplicating image tokens
        if (idx === callResults.length - 1) {
          items.push({ type: "image", data: shot.base64_jpeg, mime_type: "image/png" });
        }
        return {
          type: "function_result",
          name: call.name,
          call_id: call.id,
          result: items
        };
      });
    }

    return {
      status: "max_steps",
      interaction_id: interactionId,
      model,
      steps_executed: stepsExecuted,
      trace,
      last_screenshot_path: state.lastScreenshotPath
    };
  } catch (err) {
    if (err && err.code === "paused") {
      state.didPause = true;
      return {
        status: "paused",
        pause_reason: err.pauseReason || err.message,
        interaction_id: interactionId,
        steps_executed: stepsExecuted,
        trace,
        last_screenshot_path: state.lastScreenshotPath
      };
    }
    if (err && err.code === "timeout") {
      return {
        status: "timeout",
        error: err.message,
        interaction_id: interactionId,
        steps_executed: stepsExecuted,
        trace,
        last_screenshot_path: state.lastScreenshotPath
      };
    }
    return {
      status: "error",
      error: err instanceof Error ? err.message : String(err),
      interaction_id: interactionId,
      steps_executed: stepsExecuted,
      trace,
      last_screenshot_path: state.lastScreenshotPath
    };
  } finally {
    for (const key of state.heldKeys) {
      await callDaemon("key_up", { key }, 3000).catch(() => {});
    }
    state.heldKeys.clear();
    for (const [button, pos] of state.heldButtons.entries()) {
      await callDaemon("mouse_up", { x: pos.x, y: pos.y, coord_space: "global", button }, 3000).catch(() => {});
    }
    state.heldButtons.clear();
    if (state.didMoveMouse && !state.didPause && savedCursor) {
      await callDaemon("cursor_restore", { x: savedCursor.x, y: savedCursor.y }, 3000).catch(() => {});
    }
  }
}
