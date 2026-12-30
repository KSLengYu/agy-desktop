#!/usr/bin/env node
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { runAutopilot, getAutopilotStatus } from "./autopilot.mjs";

const SERVER_INFO = {
  name: "agy-desktop",
  version: "0.4.0"
};

const SUPPORTED_PROTOCOL_VERSIONS = new Set([
  "2025-11-25",
  "2025-06-18",
  "2025-03-26",
  "2024-11-05"
]);
const DEFAULT_PROTOCOL_VERSION = "2024-11-05";

const SOCKET_PATH = path.join(os.homedir(), ".agy-desktop", "daemon.sock");
const BIN_PATH = path.join(os.homedir(), ".agy-desktop", "bin", "AgyDesktop");

const TOOLS = [
  {
    name: "desktop_status",
    description:
      "Check AgyDesktop daemon status (permissions, pause state, event tap, active snapshot) or run control actions (pause, resume, demo_cursor, open_accessibility_settings, open_screen_recording_settings).",
    inputSchema: {
      type: "object",
      properties: {
        action: {
          type: "string",
          enum: [
            "status",
            "pause",
            "resume",
            "demo_cursor",
            "set_mode",
            "set_protect_terminals",
            "set_pause_on_mouse",
            "open_accessibility_settings",
            "open_screen_recording_settings"
          ],
          description: "Action to execute (default 'status')."
        },
        execution_mode: {
          type: "string",
          enum: ["agy", "api"],
          description: "Target execution mode when action='set_mode': 'agy' (Antigravity's own model via MCP) or 'api' (Gemini API desktop_autopilot)."
        },
        enabled: {
          type: "boolean",
          description: "Toggle value when action='set_protect_terminals' or 'set_pause_on_mouse'."
        },
        reason: {
          type: "string",
          description: "Optional pause reason when action='pause'."
        }
      },
      additionalProperties: false
    }
  },
  {
    name: "desktop_windows",
    description:
      "List open macOS windows, launch/activate apps, focus a window, or move/resize a window.",
    inputSchema: {
      type: "object",
      properties: {
        action: {
          type: "string",
          enum: ["list", "open", "focus", "move_resize"],
          description: "Window action (default 'list')."
        },
        app: {
          type: "string",
          description: "App name, bundle ID, or filter substring."
        },
        window_id: {
          type: "integer",
          description: "Target CGWindowID."
        },
        pid: {
          type: "integer",
          description: "Target process ID."
        },
        include_minimized: {
          type: "boolean",
          description: "Include off-screen/minimized windows when action='list'."
        },
        include_popups: {
          type: "boolean",
          description: "Include floating menus/popovers (layer > 0) when action='list' (default false)."
        },
        activate: {
          type: "boolean",
          description: "Bring app to foreground when action='open' (default true)."
        },
        x: { type: "number", description: "Target X in Quartz global logical points (move_resize)." },
        y: { type: "number", description: "Target Y in Quartz global logical points (move_resize)." },
        width: { type: "number", description: "Target width (move_resize)." },
        height: { type: "number", description: "Target height (move_resize)." }
      },
      additionalProperties: false
    }
  },
  {
    name: "desktop_snapshot",
    description:
      "Inspect a window's macOS Accessibility UI tree (DOM-like browser snapshot) with automatic local Vision OCR fallback (o1..oN clickable refs) for custom-rendered apps like WeChat/Qt/Electron. Redacts AXSecureTextField values as <redacted>.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "integer", description: "Target CGWindowID (defaults to frontmost window)." },
        pid: { type: "integer", description: "Target process ID." },
        app: { type: "string", description: "Target app name or bundle ID substring." },
        query: { type: "string", description: "Optional case-insensitive filter across role/title/label/value." },
        max_elements: { type: "integer", description: "Max returned elements (1-400, default 150)." },
        max_depth: { type: "integer", description: "Max BFS traversal depth (1-25, default 12)." },
        include_text: { type: "boolean", description: "Include meaningful AXStaticText nodes (default true)." },
        diff: { type: "boolean", description: "Return compact incremental diff (+ Added / ~ Changed / - Removed) relative to previous snapshot of the same window (default false)." },
        ocr: {
          type: "string",
          enum: ["auto", "always", "off"],
          description: "Local Vision OCR fallback mode: 'auto' (default; runs when meaningful AX elements < 8), 'always', or 'off'."
        }
      },
      additionalProperties: false
    }
  },
  {
    name: "desktop_screenshot",
    description:
      "Capture a window, display, or region via ScreenCaptureKit (excluding AgyDesktop overlays). Optionally draws Set-of-Mark element boxes & e1..eN labels (annotate=true) and returns the JPEG inline.",
    inputSchema: {
      type: "object",
      properties: {
        window_id: { type: "integer", description: "Target CGWindowID." },
        app: { type: "string", description: "Target app name or bundle ID substring." },
        display: { type: "integer", description: "Display index (0 = primary)." },
        region: {
          type: "object",
          properties: {
            x: { type: "number" },
            y: { type: "number" },
            width: { type: "number" },
            height: { type: "number" }
          },
          required: ["x", "y", "width", "height"],
          additionalProperties: false,
          description: "Optional crop region in Quartz global logical points."
        },
        max_dimension: { type: "integer", description: "Max width or height in pixels (320-2560, default 960)." },
        quality: { type: "number", description: "JPEG compression quality (0.3-0.95, default 0.65)." },
        include_popups: { type: "boolean", description: "For frontmost window captures, crop the display to include floating hover/context menus (default true)." },
        grid: { type: "boolean", description: "Draw 100px coordinate ruler grid matching coord_space='image' (default false)." },
        ocr: {
          type: "string",
          enum: ["auto", "always", "off"],
          description: "OCR mode when annotate=true (default 'auto')."
        },
        annotate: { type: "boolean", description: "Draw Set-of-Mark element boxes and e1..eN / o1..oN badges (default false)." },
        return_image: { type: "boolean", description: "Include inline JPEG image block in tool result (default true)." }
      },
      additionalProperties: false
    }
  },
  {
    name: "desktop_click",
    description:
      "Click a UI element by snapshot ref (e1..eN) or coordinates, invoke a specific AX action, or click an app menu bar path without hijacking the mouse.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "Element ref from desktop_snapshot (AX 'e1..eN' or OCR 'o1..oN')." },
        x: { type: "number", description: "X coordinate." },
        y: { type: "number", description: "Y coordinate." },
        coord_space: {
          type: "string",
          enum: ["global", "image", "window"],
          description: "Coordinate space when using x/y (default 'global'; 'image' maps from last desktop_screenshot)."
        },
        button: {
          type: "string",
          enum: ["left", "right", "middle"],
          description: "Mouse button (default 'left')."
        },
        count: { type: "integer", description: "Click count 1-3 (default 1)." },
        hold_ms: { type: "integer", description: "Stationary long-press hold duration in ms without drag events (0-5000, default 0)." },
        modifiers: {
          type: "array",
          items: { type: "string" },
          description: "Optional modifiers: cmd, shift, opt, ctrl, fn."
        },
        mode: {
          type: "string",
          enum: ["auto", "background", "foreground"],
          description: "'auto' tries AXPress on native elements then falls back to foreground CGEventPost with cursor restore."
        },
        window_id: { type: "integer", description: "Optional window ID for focus or coord_space='window'." },
        restore_cursor: { type: "boolean", description: "Restore human cursor after foreground click (default true)." },
        ax_action: { type: "string", description: "If set with ref, invokes AXUIElementPerformAction (e.g. 'AXPress', 'AXShowMenu')." },
        menu_path: {
          type: "array",
          items: { type: "string" },
          description: "If set, traverses app AXMenuBar items in order (e.g. ['File', 'New Window'])."
        },
        app: { type: "string", description: "Target app name for menu_path." },
        pid: { type: "integer", description: "Target PID for menu_path." }
      },
      additionalProperties: false
    }
  },
  {
    name: "desktop_type",
    description:
      "Type text (handles Chinese/emoji/multiline via clipboard-preserving Cmd+V), press a key combo, or read/write the clipboard.",
    inputSchema: {
      type: "object",
      properties: {
        action: {
          type: "string",
          enum: ["type", "key", "clipboard_get", "clipboard_set"],
          description: "Input action (default 'type')."
        },
        text: { type: "string", description: "Text to type or set to clipboard." },
        ref: { type: "string", description: "Optional element ref (AX 'e1..eN' or OCR 'o1..oN') to focus/click before typing." },
        clear: { type: "boolean", description: "Send Cmd+A + Delete before typing (default false)." },
        press_enter: { type: "boolean", description: "Press Return after typing (default false)." },
        method: {
          type: "string",
          enum: ["auto", "paste", "keys", "background"],
          description: "Typing strategy (default 'auto')."
        },
        key: { type: "string", description: "Key name when action='key' (e.g. 'return', 'tab', 'escape', 'a')." },
        modifiers: {
          type: "array",
          items: { type: "string" },
          description: "Modifiers for action='key': cmd, shift, opt, ctrl, fn."
        },
        allow_protected: {
          type: "boolean",
          description: "Explicitly allow typing into protected Terminal/IDE apps (default false)."
        }
      },
      additionalProperties: false
    }
  },
  {
    name: "desktop_mouse",
    description: "Hover, scroll, or smoothly drag using the AI virtual cursor.",
    inputSchema: {
      type: "object",
      properties: {
        action: {
          type: "string",
          enum: ["hover", "scroll", "drag"],
          description: "Mouse action."
        },
        ref: { type: "string", description: "Optional element ref (AX 'e1..eN' or OCR 'o1..oN') for hover/scroll." },
        x: { type: "number", description: "X coordinate for hover/scroll." },
        y: { type: "number", description: "Y coordinate for hover/scroll." },
        dx: { type: "number", description: "Horizontal scroll delta in pixels (scroll)." },
        dy: { type: "number", description: "Vertical scroll delta in pixels (scroll; negative = scroll down)." },
        from_x: { type: "number", description: "Start X (drag)." },
        from_y: { type: "number", description: "Start Y (drag)." },
        to_x: { type: "number", description: "End X (drag)." },
        to_y: { type: "number", description: "End Y (drag)." },
        coord_space: {
          type: "string",
          enum: ["global", "image", "window"],
          description: "Coordinate space (default 'global')."
        },
        window_id: { type: "integer", description: "Optional window ID." },
        duration_ms: { type: "integer", description: "Drag duration in ms (120-2000, default 220)." },
        restore_cursor: { type: "boolean", description: "Restore human cursor after drag (default true)." }
      },
      required: ["action"],
      additionalProperties: false
    }
  },
  {
    name: "desktop_batch",
    description:
      "Execute an ordered sequence of desktop actions (click, hover, type, key, scroll, drag, wait, menu_click, ax_action, focus) in one round-trip. Stops immediately if paused by user takeover or ⌃⌥Esc.",
    inputSchema: {
      type: "object",
      properties: {
        actions: {
          type: "array",
          items: { type: "object" },
          description: "Ordered list of step objects, each with 'op' plus step parameters."
        }
      },
      required: ["actions"],
      additionalProperties: false
    }
  },
  {
    name: "desktop_autopilot",
    description:
      "Run a multi-step macOS desktop GUI task in one high-speed loop using the Gemini Interactions API native desktop computer_use tool (gemini-helium by default) directly over AgyDesktop's Unix socket. Stops immediately on yield_to_user, safety_decision require_confirmation, user takeover, or ⌃⌥Esc. Requires GEMINI_API_KEY env var or ~/.agy-desktop/autopilot.json.",
    inputSchema: {
      type: "object",
      properties: {
        goal: { type: "string", description: "Clear task goal to accomplish on the macOS desktop (required unless resuming a pending_call)." },
        app: { type: "string", description: "Optional initial macOS app name or bundle ID to open/focus." },
        window_id: { type: "integer", description: "Optional initial CGWindowID to focus and capture." },
        scope: {
          type: "string",
          enum: ["auto", "window", "display"],
          description: "Screenshot scope ('auto' uses window when app/window_id set, else primary display)."
        },
        model: { type: "string", description: "Gemini model (default 'gemini-helium')." },
        thinking_level: {
          type: "string",
          enum: ["minimal", "low", "medium", "high"],
          description: "Thinking level for speed vs precision (default 'low')."
        },
        max_steps: { type: "integer", description: "Max desktop actions before stopping (1-40, default 15)." },
        timeout_sec: { type: "integer", description: "Max wall-clock seconds (10-240, default 90)." },
        resume_interaction_id: { type: "string", description: "Resume a previous needs_confirmation run after explicit user approval." },
        approve_call_id: { type: "string", description: "Approved call_id from pending_call when resuming." },
        pending_call: {
          type: "object",
          description: "Exact pending_call object returned by a prior needs_confirmation response."
        }
      },
      additionalProperties: false
    }
  }
];

// MARK: - Persistent Daemon Unix Socket Client

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

let persistentSocket = null;
let connectPromise = null;
let persistentBuf = Buffer.alloc(0);
let nextReqSeq = 1;
const pendingRequests = new Map();
const IDEMPOTENT_READ_METHODS = new Set([
  "status",
  "list_windows",
  "snapshot_ui",
  "screenshot",
  "cursor_get",
  "clipboard_get"
]);

function resetPersistentSocket(err) {
  const sock = persistentSocket;
  persistentSocket = null;
  persistentBuf = Buffer.alloc(0);
  if (sock) {
    sock.removeAllListeners();
    sock.destroy();
  }
  const reason = err || new Error("AgyDesktop daemon socket closed");
  for (const [id, entry] of pendingRequests.entries()) {
    clearTimeout(entry.timer);
    pendingRequests.delete(id);
    entry.reject(reason);
  }
}

function getOrConnectSocket() {
  if (persistentSocket && !persistentSocket.destroyed && persistentSocket.writable) {
    return Promise.resolve(persistentSocket);
  }
  if (connectPromise) return connectPromise;

  connectPromise = new Promise((resolve, reject) => {
    const sock = net.createConnection({ path: SOCKET_PATH });
    let connected = false;

    const onConnect = () => {
      connected = true;
      sock.setNoDelay(true);
      persistentSocket = sock;
      persistentBuf = Buffer.alloc(0);
      sock.on("data", (chunk) => {
        persistentBuf = Buffer.concat([persistentBuf, chunk]);
        let nl;
        while ((nl = persistentBuf.indexOf(0x0a)) !== -1) {
          const line = persistentBuf.subarray(0, nl).toString("utf8").trim();
          persistentBuf = persistentBuf.subarray(nl + 1);
          if (!line) continue;
          let parsed;
          try {
            parsed = JSON.parse(line);
          } catch (parseErr) {
            resetPersistentSocket(new Error(`Invalid daemon JSON response: ${parseErr.message}`));
            return;
          }
          const entry = pendingRequests.get(parsed.id);
          if (entry) {
            clearTimeout(entry.timer);
            pendingRequests.delete(parsed.id);
            entry.resolve(parsed);
          }
        }
      });
      sock.on("error", (err) => resetPersistentSocket(err));
      sock.on("close", () => resetPersistentSocket(new Error("Daemon closed connection")));
      resolve(sock);
    };

    sock.once("connect", onConnect);
    sock.once("error", (err) => {
      if (!connected) {
        sock.removeAllListeners();
        sock.destroy();
        reject(err);
      }
    });
  }).finally(() => {
    connectPromise = null;
  });

  return connectPromise;
}

async function sendOnce(method, params, timeoutMs) {
  const sock = await getOrConnectSocket();
  return new Promise((resolve, reject) => {
    const reqId = `r${nextReqSeq++}`;
    const payload = JSON.stringify({ id: reqId, method, params: params || {} }) + "\n";
    const timer = setTimeout(() => {
      pendingRequests.delete(reqId);
      const tErr = new Error(`AgyDesktop daemon timeout after ${timeoutMs}ms on '${method}'`);
      tErr.code = "ETIMEDOUT";
      reject(tErr);
    }, timeoutMs);
    pendingRequests.set(reqId, { resolve, reject, timer });
    sock.write(payload, (err) => {
      if (err) {
        err.agyWriteFailed = true;
        const entry = pendingRequests.get(reqId);
        if (entry) {
          clearTimeout(entry.timer);
          pendingRequests.delete(reqId);
          entry.reject(err);
        }
      }
    });
  });
}

let launchPromise = null;

function launchDaemon() {
  try {
    const child = spawn(BIN_PATH, [], {
      detached: true,
      stdio: "ignore"
    });
    child.unref();
  } catch {
    // ignore spawn errors; polling will report connection failure
  }
}

async function ensureDaemonRunning() {
  if (launchPromise) return launchPromise;
  launchPromise = (async () => {
    launchDaemon();
    const deadline = Date.now() + 6000;
    let lastErr = null;
    while (Date.now() < deadline) {
      await sleep(150);
      try {
        await sendOnce("status", {}, 1500);
        return;
      } catch (retryErr) {
        lastErr = retryErr;
        const retryable = !retryErr ||
          retryErr.code === "ENOENT" ||
          retryErr.code === "ECONNREFUSED" ||
          retryErr.code === "ETIMEDOUT" ||
          retryErr.code === "EPIPE" ||
          retryErr.code === "ECONNRESET" ||
          /timeout|closed connection/i.test(retryErr.message || "");
        if (!retryable) {
          throw retryErr;
        }
      }
    }
    throw new Error(
      `Could not connect to AgyDesktop daemon at ${SOCKET_PATH} after launching ${BIN_PATH}: ${lastErr ? lastErr.message : "timeout"}`
    );
  })();
  try {
    await launchPromise;
  } finally {
    launchPromise = null;
  }
}

async function callDaemon(method, params, timeoutMs = 15000) {
  try {
    return await sendOnce(method, params, timeoutMs);
  } catch (err) {
    const code = err && err.code;
    const msg = err && err.message ? err.message : "";
    if (code === "ENOENT" || code === "ECONNREFUSED") {
      await ensureDaemonRunning();
      return await sendOnce(method, params, timeoutMs);
    }
    const dropped = code === "EPIPE" || code === "ECONNRESET" || /closed connection/i.test(msg);
    if (dropped && (err.agyWriteFailed || IDEMPOTENT_READ_METHODS.has(method))) {
      resetPersistentSocket(err);
      try {
        return await sendOnce(method, params, timeoutMs);
      } catch (retryErr) {
        if (retryErr && (retryErr.code === "ENOENT" || retryErr.code === "ECONNREFUSED")) {
          await ensureDaemonRunning();
          return await sendOnce(method, params, timeoutMs);
        }
        throw retryErr;
      }
    }
    throw err;
  }
}

function estimateBatchTimeoutMs(actions) {
  let estimatedMs = 0;
  for (const step of Array.isArray(actions) ? actions : []) {
    const op = String(step?.op ?? step?.action ?? "").toLowerCase();
    if (op === "wait" || op === "sleep") {
      const ms = Number(step?.ms ?? 300);
      estimatedMs += Number.isFinite(ms) ? Math.max(0, Math.min(10000, ms)) : 300;
    } else if (op === "drag") {
      const ms = Number(step?.duration_ms ?? 220);
      estimatedMs += (Number.isFinite(ms) ? Math.max(120, Math.min(2000, ms)) : 220) + 500;
    } else if (op === "click") {
      const ms = Number(step?.hold_ms ?? 0);
      estimatedMs += (Number.isFinite(ms) ? Math.max(0, Math.min(5000, ms)) : 0) + 400;
    } else {
      estimatedMs += 400;
    }
  }
  return Math.max(30000, Math.min(180000, estimatedMs + 15000));
}

// MARK: - Tool Routing

function formatJsonResult(obj, isError = false) {
  return {
    content: [{ type: "text", text: JSON.stringify(obj, null, 2) }],
    ...(isError ? { isError: true } : {})
  };
}

async function executeTool(name, args = {}) {
  let resp;
  switch (name) {
    case "desktop_status": {
      const action = args.action || "status";
      if (action === "status") {
        resp = await callDaemon("status", {}, 15000);
        if (resp && resp.ok && resp.result) {
          resp = {
            ...resp,
            result: {
              ...resp.result,
              autopilot: getAutopilotStatus()
            }
          };
        }
      } else {
        resp = await callDaemon("control", {
          action,
          reason: args.reason,
          execution_mode: args.execution_mode,
          enabled: args.enabled
        }, 15000);
      }
      break;
    }

    case "desktop_windows": {
      const action = args.action || "list";
      if (action === "list") {
        resp = await callDaemon("list_windows", {
          app: args.app,
          include_minimized: args.include_minimized,
          include_popups: args.include_popups
        }, 15000);
      } else if (action === "open") {
        resp = await callDaemon("open_app", {
          app: args.app,
          activate: args.activate
        }, 15000);
      } else if (action === "focus") {
        resp = await callDaemon("focus_window", {
          window_id: args.window_id,
          pid: args.pid,
          app: args.app
        }, 15000);
      } else if (action === "move_resize") {
        resp = await callDaemon("move_resize_window", {
          window_id: args.window_id,
          pid: args.pid,
          app: args.app,
          x: args.x,
          y: args.y,
          width: args.width,
          height: args.height
        }, 15000);
      } else {
        return formatJsonResult({ ok: false, error: `Unknown action '${action}'` }, true);
      }
      break;
    }

    case "desktop_snapshot": {
      resp = await callDaemon("snapshot_ui", {
        window_id: args.window_id,
        pid: args.pid,
        app: args.app,
        query: args.query,
        max_elements: args.max_elements,
        max_depth: args.max_depth,
        include_text: args.include_text,
        diff: args.diff,
        ocr: args.ocr
      }, 20000);
      if (resp.ok && resp.result && typeof resp.result.text === "string") {
        return {
          content: [{ type: "text", text: resp.result.text }]
        };
      }
      break;
    }

    case "desktop_screenshot": {
      resp = await callDaemon("screenshot", {
        window_id: args.window_id,
        app: args.app,
        display: args.display,
        region: args.region,
        max_dimension: args.max_dimension,
        quality: args.quality,
        include_popups: args.include_popups,
        grid: args.grid,
        ocr: args.ocr,
        annotate: args.annotate,
        return_image: args.return_image !== false
      }, 30000);
      if (resp.ok && resp.result) {
        const r = resp.result;
        const meta = {
          path: r.path,
          capture_bounds: r.capture_bounds,
          image_size: r.image_size,
          window_id: r.window_id,
          app: r.app,
          annotated: r.annotated,
          grid: r.grid,
          snapshot_id: r.snapshot_id
        };
        const textParts = [JSON.stringify(meta, null, 2)];
        if (r.snapshot_text) {
          textParts.push("\n" + r.snapshot_text);
        }
        const content = [{ type: "text", text: textParts.join("\n") }];
        if (args.return_image !== false && r.base64_jpeg) {
          content.push({
            type: "image",
            data: r.base64_jpeg,
            mimeType: "image/jpeg"
          });
        }
        return { content };
      }
      break;
    }

    case "desktop_click": {
      if (Array.isArray(args.menu_path) && args.menu_path.length > 0) {
        resp = await callDaemon("menu_click", {
          app: args.app,
          pid: args.pid,
          path: args.menu_path
        }, 15000);
      } else if (args.ax_action) {
        resp = await callDaemon("ax_action", {
          ref: args.ref,
          action: args.ax_action
        }, 15000);
      } else {
        resp = await callDaemon("click", {
          ref: args.ref,
          x: args.x,
          y: args.y,
          coord_space: args.coord_space,
          button: args.button,
          count: args.count,
          modifiers: args.modifiers,
          mode: args.mode,
          window_id: args.window_id,
          restore_cursor: args.restore_cursor,
          hold_ms: args.hold_ms
        }, 15000);
      }
      break;
    }

    case "desktop_type": {
      const action = args.action || "type";
      if (action === "type") {
        resp = await callDaemon("type_text", {
          text: args.text,
          ref: args.ref,
          clear: args.clear,
          press_enter: args.press_enter,
          method: args.method,
          allow_protected: args.allow_protected
        }, 15000);
      } else if (action === "key") {
        resp = await callDaemon("press_key", {
          key: args.key,
          modifiers: args.modifiers,
          allow_protected: args.allow_protected
        }, 15000);
      } else if (action === "clipboard_get") {
        resp = await callDaemon("clipboard_get", {}, 10000);
      } else if (action === "clipboard_set") {
        resp = await callDaemon("clipboard_set", { text: args.text }, 10000);
      } else {
        return formatJsonResult({ ok: false, error: `Unknown action '${action}'` }, true);
      }
      break;
    }

    case "desktop_mouse": {
      const action = args.action;
      if (action === "hover") {
        resp = await callDaemon("hover", {
          ref: args.ref,
          x: args.x,
          y: args.y,
          coord_space: args.coord_space,
          window_id: args.window_id
        }, 15000);
      } else if (action === "scroll") {
        resp = await callDaemon("scroll", {
          dx: args.dx,
          dy: args.dy,
          ref: args.ref,
          x: args.x,
          y: args.y,
          coord_space: args.coord_space,
          window_id: args.window_id
        }, 15000);
      } else if (action === "drag") {
        resp = await callDaemon("drag", {
          from_x: args.from_x,
          from_y: args.from_y,
          to_x: args.to_x,
          to_y: args.to_y,
          coord_space: args.coord_space,
          window_id: args.window_id,
          duration_ms: args.duration_ms,
          restore_cursor: args.restore_cursor
        }, 20000);
      } else {
        return formatJsonResult({ ok: false, error: `Unknown action '${action}'` }, true);
      }
      break;
    }

    case "desktop_batch": {
      const actions = args.actions || [];
      resp = await callDaemon("batch", { actions }, estimateBatchTimeoutMs(actions));
      break;
    }

    case "desktop_autopilot": {
      const outcome = await runAutopilot(args, callDaemon);
      const isErr = outcome.status === "error" || outcome.status === "permission_required";
      return formatJsonResult(outcome, isErr);
    }

    default:
      return formatJsonResult({ ok: false, error: `Unknown tool '${name}'` }, true);
  }

  if (!resp || !resp.ok) {
    return formatJsonResult(
      {
        ok: false,
        error: resp && resp.error ? resp.error : { code: "unknown_error", message: "Empty daemon response" }
      },
      true
    );
  }
  return formatJsonResult(resp.result);
}

// MARK: - MCP Stdio Transport (Content-Length & NDJSON)

async function handleRequest(msg) {
  const isNotification = msg?.id === undefined || msg?.id === null;
  const id = msg?.id;
  const method = msg?.method;
  const params = msg?.params || {};

  if (method === "initialize") {
    const requested = params.protocolVersion;
    const protocolVersion = SUPPORTED_PROTOCOL_VERSIONS.has(requested)
      ? requested
      : DEFAULT_PROTOCOL_VERSION;
    return {
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion,
        capabilities: { tools: {} },
        serverInfo: SERVER_INFO
      }
    };
  }

  if (method === "notifications/initialized" || method === "notifications/cancelled") {
    return null;
  }

  if (method === "ping") {
    return { jsonrpc: "2.0", id, result: {} };
  }

  if (method === "tools/list") {
    return { jsonrpc: "2.0", id, result: { tools: TOOLS } };
  }

  if (method === "tools/call") {
    const toolName = params.name;
    const toolArgs = params.arguments || {};
    try {
      const result = await executeTool(toolName, toolArgs);
      return { jsonrpc: "2.0", id, result };
    } catch (err) {
      return {
        jsonrpc: "2.0",
        id,
        result: formatJsonResult(
          { ok: false, error: { code: "mcp_error", message: err instanceof Error ? err.message : String(err) } },
          true
        )
      };
    }
  }

  if (isNotification) return null;
  return {
    jsonrpc: "2.0",
    id,
    error: { code: -32601, message: `Method not found: ${method}` }
  };
}

function writeFrame(payload, useContentLength) {
  const serialized = JSON.stringify(payload);
  if (useContentLength) {
    const len = Buffer.byteLength(serialized, "utf8");
    process.stdout.write(`Content-Length: ${len}\r\n\r\n${serialized}`);
  } else {
    process.stdout.write(`${serialized}\n`);
  }
}

function startServer() {
  let buffer = Buffer.alloc(0);
  let inFlight = 0;
  let stdinEnded = false;

  const maybeExit = () => {
    if (stdinEnded && inFlight === 0) {
      resetPersistentSocket();
      process.exit(0);
    }
  };

  const dispatchJson = (jsonText, useContentLength) => {
    let parsed;
    try {
      parsed = JSON.parse(jsonText);
    } catch {
      writeFrame(
        { jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } },
        useContentLength
      );
      return;
    }
    inFlight += 1;
    Promise.resolve(handleRequest(parsed))
      .then((resp) => {
        if (resp) writeFrame(resp, useContentLength);
      })
      .catch((err) => {
        if (parsed?.id !== undefined && parsed?.id !== null) {
          writeFrame(
            {
              jsonrpc: "2.0",
              id: parsed.id,
              error: { code: -32603, message: err instanceof Error ? err.message : String(err) }
            },
            useContentLength
          );
        }
      })
      .finally(() => {
        inFlight -= 1;
        maybeExit();
      });
  };

  const drainBuffer = () => {
    while (buffer.length > 0) {
      const preview = buffer.slice(0, Math.min(buffer.length, 64)).toString("utf8");
      if (/^\s*Content-Length\s*:/i.test(preview)) {
        const crlfSep = buffer.indexOf("\r\n\r\n");
        const lfSep = buffer.indexOf("\n\n");
        let sepIdx = -1;
        let sepLen = 0;
        if (crlfSep !== -1 && (lfSep === -1 || crlfSep < lfSep)) {
          sepIdx = crlfSep;
          sepLen = 4;
        } else if (lfSep !== -1) {
          sepIdx = lfSep;
          sepLen = 2;
        }
        if (sepIdx === -1) return;

        const headerText = buffer.slice(0, sepIdx).toString("utf8");
        const m = headerText.match(/Content-Length\s*:\s*(\d+)/i);
        if (!m) {
          buffer = buffer.slice(sepIdx + sepLen);
          continue;
        }
        const bodyLen = Number(m[1]);
        const totalLen = sepIdx + sepLen + bodyLen;
        if (buffer.length < totalLen) return;

        const jsonText = buffer.slice(sepIdx + sepLen, totalLen).toString("utf8");
        buffer = buffer.slice(totalLen);
        dispatchJson(jsonText, true);
      } else {
        const nlIdx = buffer.indexOf("\n");
        if (nlIdx === -1) return;
        const line = buffer.slice(0, nlIdx).toString("utf8").trim();
        buffer = buffer.slice(nlIdx + 1);
        if (!line) continue;
        dispatchJson(line, false);
      }
    }
  };

  process.stdin.on("data", (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    drainBuffer();
  });

  process.stdin.on("end", () => {
    stdinEnded = true;
    maybeExit();
  });
}

startServer();
