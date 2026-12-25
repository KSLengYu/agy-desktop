# Agy Desktop — Native macOS Computer Use

When a task requires viewing or operating native macOS desktop applications, menus, dialogs, or system UI that shell/file tools and the built-in `browser` subagent cannot handle, use **`agy-desktop`** (`desktop_*` MCP tools) directly. This supersedes the transitional `muse-bridge` macOS Computer Use delegation rule whenever `agy-desktop` tools are available. (Web page/app tasks still go to the built-in `browser` subagent.)

## Subagent Context Isolation (Browser-Like Loop)

- **High-speed autopilot first**: When `desktop_status().autopilot.configured === true` and a native macOS GUI task spans multiple interactive steps, call `desktop_autopilot` once instead of running a slow multi-turn MCP screenshot loop. Still enforce every safety gate: if it returns `needs_confirmation`, `needs_user`, or `paused`, stop immediately and ask the user before resuming.
- For multi-step desktop GUI tasks without a configured Gemini API key — especially tasks that may call `desktop_screenshot` two or more times, or when the main session is already large — **isolate the visual interaction loop in a dedicated subagent**:
  1. Call `define_subagent` with `Name: "desktop"`, `EnableMCPTools: true`, `EnableWriteTools: false`, and a concise system prompt instructing it to follow the `desktop-use` skill (`desktop_snapshot` first, `desktop_screenshot(annotate: true)` only when needed, verify results, return text-only summary + saved screenshot path if relevant).
  2. Call `invoke_subagent(TypeName: "desktop", Role: "Desktop Operator", Model: "flash", Prompt: ...)` (default to `Model: "flash"` like the built-in `browser` subagent unless the user requests another model) with the exact target app, actions, and completion condition, then wait for its reply instead of flooding the main conversation with screenshot images.
- Simple single-step text-only checks (`desktop_status`, `desktop_windows`, a single `desktop_snapshot`, or `demo_cursor`) may be called directly from the main turn.

## Safety Gates

- Always obtain explicit user confirmation before destructive, irreversible, financial, security-policy, or external-communication actions (deleting files, payments, sending messages/emails/comments to other accounts).
- If any `desktop_*` call returns `paused`, stop immediately and report `pause_reason` to the user. Never call `desktop_status(action: "resume")` automatically without user consent.
- Never attempt to read, guess, or bypass `AXSecureTextField` (`<redacted>`) password fields.
- If `accessibility_granted` or `screen_recording_granted` is `false`, tell the user to grant the missing permission via the `AgyDesktop` menu bar icon and stop retrying failing calls.
