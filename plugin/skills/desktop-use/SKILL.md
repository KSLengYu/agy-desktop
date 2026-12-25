---
name: desktop-use
description: Operate native macOS desktop applications through AgyDesktop (`desktop_*` MCP tools) with browser-like UI snapshots, Set-of-Mark window screenshots, independent AI virtual cursor feedback, and safe human-takeover handling.
---

# Desktop Use Workflow (`agy-desktop`)

Use `AgyDesktop` to inspect and control native macOS apps the same way the built-in `browser` agent operates web pages: structure first (`desktop_snapshot`), annotated visual confirmation when needed (`desktop_screenshot(annotate: true)`), act via short refs (`e1..eN`), then verify.

## Execution Modes (`AGY` vs `API`)

- Check `desktop_status().execution_mode` (toggleable from the `AgyDesktop` menu bar or `desktop_status(action: "set_mode", execution_mode: "agy" | "api")`):
  - **`"api"` mode**: When `autopilot.configured === true` and the task needs multiple interactive GUI steps, prefer a single **`desktop_autopilot`** call (`goal`, optional `app`, `thinking_level: "low"`). It calls the Gemini Interactions API (`environment: "desktop"`, default `gemini-helium`) directly over `AgyDesktop`'s Unix socket in one MCP turn while showing live intent in the high-contrast floating HUD (`API` badge).
  - **`"agy"` mode**: Run directly with Antigravity's own model using the standard loop below (does not call Gemini API).
- If `desktop_autopilot` returns:
  - `needs_confirmation`: stop and show `explanation` + `pending_call` to the user; only resume (`resume_interaction_id`, `approve_call_id`, `pending_call`) after explicit approval.
  - `needs_user`: stop and relay `reason` to the user.
  - `paused`: stop immediately and report `pause_reason`; never auto-resume.
- Pass `diff: true` on follow-up `desktop_snapshot` calls to get compact incremental updates (`+ Added / ~ Changed / - Removed`). If an action returns `stale_ref`, re-run `desktop_snapshot`.
- Typing into Terminal/IDE apps returns `protected_app_blocked` by default to prevent self-injection; only pass `allow_protected: true` with explicit user consent.
- Emergency stop: single `Esc` while active, double-tap `Esc` anytime, `⌃⌥Esc`, moving the mouse (when enabled), or clicking the HUD Pause button.

## Standard Loop

1. **Check health & permissions** (once per task or after an error):
   - Call `desktop_status()`.
   - If `accessibility_granted` or `screen_recording_granted` is `false`, do not loop on failing calls. Tell the user which toggle to enable in **System Settings > Privacy & Security**, or call `desktop_status(action: "open_accessibility_settings")` / `desktop_status(action: "open_screen_recording_settings")` once if helpful.
   - If `paused` is `true`, **stop and ask the user** before calling `resume` unless they explicitly asked you to resume.

2. **Locate or launch the target window**:
   - Call `desktop_windows(action: "list")` to inspect open windows (`window_id`, `pid`, `app`, `title`, `bounds`).
   - Use `desktop_windows(action: "open", app: "System Settings")` to launch/activate an app, or `action: "focus"` to raise a specific window.

3. **Read the UI structure first (`desktop_snapshot`)**:
   - Call `desktop_snapshot(window_id: ..., query: ...)` to get compact browser-like lines with short refs (`[e1..eN]` from AX, and automatic offline **Vision OCR** fallback `[o1..oN]` when a custom-rendered app like WeChat/Qt/Electron exposes fewer than 8 meaningful AX elements).
   - Override with `ocr: "always"` or `ocr: "off"` when needed.
   - Prefer `ref` targeting (`e*` or `o*`) over raw pixel guessing.
   - Password fields (`AXSecureTextField`) are always redacted as `<redacted>` and excluded from OCR.

4. **Capture an annotated screenshot when needed (`desktop_screenshot`)**:
   - Use `desktop_screenshot(window_id: ..., annotate: true)` for visual verification, textless icons, or canvas apps. Frontmost window captures default to `include_popups: true` (display crop padded 16pt) so floating hover/context menus are included automatically.
   - Pass `grid: true` to draw a 100px coordinate ruler matching `coord_space: "image"` directly (handy for clicking small textless icons).
   - Default `max_dimension` is `1024` and `quality` is `0.72` for lean round-trips.

5. **Act cleanly**:
   - `desktop_click(ref: "e12")` or `desktop_click(ref: "o4")`: in `mode: "auto"` (default), native non-web AX controls try background `AXPress` first with an emerald ripple and virtual cursor glide, then fall back to foreground `CGEventPost` with automatic human cursor restore.
   - `desktop_click(..., hold_ms: 800)`: performs a stationary long-press without sending drag events (shows a pulsing ring).
   - `desktop_click(menu_path: ["File", "New Window"], app: "Finder")`: triggers macOS menu bar commands cleanly via `AXMenuBar` without hijacking the mouse.
   - `desktop_type(text: "中文内容", ref: "e5", clear: true, press_enter: true)`: non-ASCII (Chinese/emoji), multiline, or strings > 20 chars automatically use clipboard-preserving `Cmd+V`.
   - `desktop_mouse(action: "scroll" | "hover" | "drag", ...)`: hover, pixel scroll (`dy < 0` scrolls down), or smooth drag.
   - `desktop_batch(actions: [...])`: chain deterministic steps in one round-trip; saves and restores the human cursor once at the end of the batch (no jump between steps). Stops immediately if paused by user takeover or `⌃⌥Esc`.

6. **Verify state**:
   - After significant state changes (navigation, submit, dialog dismissal), re-run `desktop_snapshot` or `desktop_screenshot` to confirm the result.

## Pause, Takeover & Safety

- Physical mouse movement (> 80pt while AI is acting), mouse clicks, or pressing `⌃⌥Esc` immediately pauses `AgyDesktop`.
- On a `paused` error, stop acting immediately and tell the user why it paused (`pause_reason`).
- Always ask the user for confirmation before irreversible, destructive, financial, security-policy, or external-communication actions (deleting files, payments, sending emails/messages/comments).
