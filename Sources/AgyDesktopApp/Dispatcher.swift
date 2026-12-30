import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

final class Dispatcher {
    static let shared = Dispatcher()
    private init() {}

    func handle(_ req: RPCRequest) -> RPCResponse {
        let params = req.params ?? [:]
        do {
            let value = try dispatch(method: req.method, params: params)
            return RPCResponse.success(id: req.id, value: value)
        } catch let err as DesktopError {
            return RPCResponse.failure(id: req.id, code: err.code, message: err.message, details: err.details)
        } catch {
            return RPCResponse.failure(id: req.id, code: "internal_error", message: error.localizedDescription)
        }
    }

    private func buildStatusDTO() -> DaemonStatusDTO {
        DaemonStatusDTO(
            version: AGY_APP_VERSION,
            pid: ProcessInfo.processInfo.processIdentifier,
            socketPath: AgyPaths.socketPath,
            accessibilityGranted: AXIsProcessTrusted(),
            screenRecordingGranted: ScreenCaptureEngine.shared.isScreenRecordingGranted(),
            eventTapActive: SafetyMonitor.shared.isEventTapActive,
            paused: SafetyMonitor.shared.isPaused,
            pauseReason: SafetyMonitor.shared.pauseReason,
            aiActive: SafetyMonitor.shared.isAIActive,
            lastAction: SafetyMonitor.shared.lastAction,
            activeSnapshotId: AccessibilityEngine.shared.activeSnapshotId,
            executionMode: AgyConfigStore.shared.executionMode,
            protectTerminals: AgyConfigStore.shared.protectTerminals,
            pauseOnMouseMove: SafetyMonitor.shared.pauseOnMouseMove,
            primaryDisplayBounds: RectDTO(CGDisplayBounds(CGMainDisplayID()))
        )
    }

    private func dispatch(method: String, params: [String: AnyCodable]) throws -> AnyCodable {
        switch method {
        case "status":
            return try AnyCodable.fromEncodable(buildStatusDTO())

        case "control":
            let action = (params.string("action") ?? "status").lowercased()
            switch action {
            case "status":
                return try AnyCodable.fromEncodable(buildStatusDTO())
            case "pause":
                SafetyMonitor.shared.pause(reason: params.string("reason") ?? "Paused by client")
                return AnyCodable(["ok": true, "paused": true])
            case "resume":
                SafetyMonitor.shared.resume()
                return AnyCodable(["ok": true, "paused": false])
            case "demo_cursor", "demo":
                OverlayManager.shared.runDemoAnimation()
                return AnyCodable(["ok": true, "demo": "started"])
            case "open_accessibility_settings":
                AppDelegate.openAccessibilitySettings(prompt: true)
                return AnyCodable(["ok": true, "opened": "accessibility"])
            case "open_screen_recording_settings":
                AppDelegate.openScreenRecordingSettings(prompt: true)
                return AnyCodable(["ok": true, "opened": "screen_recording"])
            case "set_overlay":
                let enabled = params.bool("enabled") ?? true
                OverlayManager.shared.setOverlayEnabled(enabled)
                return AnyCodable(["ok": true, "overlay_enabled": enabled])
            case "set_mode":
                let mode = (params.string("execution_mode") ?? params.string("mode") ?? "agy").lowercased()
                let normalized = (mode == "api") ? "api" : "agy"
                AgyConfigStore.shared.setExecutionMode(normalized)
                OverlayManager.shared.setExecutionMode(normalized)
                return AnyCodable(["ok": true, "execution_mode": normalized])
            case "set_protect_terminals":
                let enabled = params.bool("enabled") ?? true
                AgyConfigStore.shared.setProtectTerminals(enabled)
                return AnyCodable(["ok": true, "protect_terminals": enabled])
            case "set_pause_on_mouse":
                let enabled = params.bool("enabled") ?? true
                SafetyMonitor.shared.pauseOnMouseMove = enabled
                return AnyCodable(["ok": true, "pause_on_mouse_move": enabled])
            default:
                throw DesktopError("invalid_params", "Unknown control action '\(action)'")
            }

        case "list_windows":
            let wins = WindowManager.shared.listWindows(
                appFilter: params.string("app"),
                includeMinimized: params.bool("include_minimized") ?? false,
                includePopups: params.bool("include_popups") ?? false
            )
            return try AnyCodable.fromEncodable(["windows": wins])

        case "open_app":
            guard let app = params.string("app") else {
                throw DesktopError("invalid_params", "'app' is required")
            }
            let out = try WindowManager.shared.openApp(app, activate: params.bool("activate") ?? true)
            SafetyMonitor.shared.setLastAction("Opened \(app)")
            return AnyCodable(out.mapValues { $0.value })

        case "focus_window":
            let win = try WindowManager.shared.focusWindow(
                windowId: params.uint32("window_id"),
                pid: params.int32("pid"),
                app: params.string("app")
            )
            SafetyMonitor.shared.setLastAction("Focused \(win.app)")
            return try AnyCodable.fromEncodable(win)

        case "move_resize_window":
            let win = try WindowManager.shared.moveResizeWindow(
                windowId: params.uint32("window_id"),
                pid: params.int32("pid"),
                app: params.string("app"),
                x: params.double("x"),
                y: params.double("y"),
                width: params.double("width"),
                height: params.double("height")
            )
            SafetyMonitor.shared.setLastAction("Moved/resized \(win.app)")
            return try AnyCodable.fromEncodable(win)

        case "snapshot_ui":
            let snap = try AccessibilityEngine.shared.snapshotUI(
                windowId: params.uint32("window_id"),
                pid: params.int32("pid"),
                app: params.string("app"),
                query: params.string("query"),
                maxElements: params.int("max_elements") ?? 150,
                maxDepth: params.int("max_depth") ?? 12,
                includeText: params.bool("include_text") ?? true,
                ocr: params.string("ocr") ?? "auto",
                diff: params.bool("diff") ?? false
            )
            OverlayManager.shared.setWindowGlow(snap.window.bounds.cgRect)
            OverlayManager.shared.endActivity(fadeAfter: 4.0)
            SafetyMonitor.shared.setLastAction("Snapshot \(snap.snapshotId) (\(snap.elementCount) els\(snap.ocrUsed ? ", OCR" : ""))")
            return try AnyCodable.fromEncodable(snap)

        case "screenshot":
            if params.bool("check_paused") == true && SafetyMonitor.shared.isPaused {
                let reason = SafetyMonitor.shared.pauseReason ?? "Paused"
                throw DesktopError("paused", "AI control is paused (\(reason)). Resume via AgyDesktop menu bar or HUD before capturing.")
            }
            var region: CGRect?
            if let r = params.dict("region"),
               let rx = r.double("x"), let ry = r.double("y"),
               let rw = r.double("width"), let rh = r.double("height") {
                region = CGRect(x: rx, y: ry, width: rw, height: rh)
            }
            let shot = try ScreenCaptureEngine.shared.capture(
                windowId: params.uint32("window_id"),
                app: params.string("app"),
                displayIndex: params.int("display"),
                region: region,
                maxDimension: params.int("max_dimension") ?? 960,
                quality: params.double("quality") ?? 0.65,
                format: params.string("format") ?? "jpeg",
                includePopups: params.bool("include_popups") ?? true,
                grid: params.bool("grid") ?? false,
                ocr: params.string("ocr") ?? "auto",
                annotate: params.bool("annotate") ?? false,
                returnImage: params.bool("return_image") ?? true
            )
            SafetyMonitor.shared.setLastAction("Screenshot \(shot.imageSize.width)x\(shot.imageSize.height)")
            return try AnyCodable.fromEncodable(shot)

        case "click":
            return try withAIActivity("Click") {
                let res = try InputEngine.shared.click(
                    ref: params.string("ref"),
                    x: params.double("x"),
                    y: params.double("y"),
                    coordSpace: params.string("coord_space") ?? "global",
                    button: params.string("button") ?? "left",
                    count: params.int("count") ?? 1,
                    modifiers: params.strings("modifiers"),
                    mode: params.string("mode") ?? "auto",
                    windowId: params.uint32("window_id"),
                    restoreCursor: params.bool("restore_cursor") ?? true,
                    holdMs: params.int("hold_ms") ?? 0
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "hover":
            return try withAIActivity("Hover") {
                let res = try InputEngine.shared.hover(
                    ref: params.string("ref"),
                    x: params.double("x"),
                    y: params.double("y"),
                    coordSpace: params.string("coord_space") ?? "global",
                    windowId: params.uint32("window_id")
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "ax_action":
            guard let ref = params.string("ref"), let action = params.string("action") else {
                throw DesktopError("invalid_params", "'ref' and 'action' are required")
            }
            return try withAIActivity("AX \(action)") {
                let res = try AccessibilityEngine.shared.performAXAction(ref: ref, action: action)
                return AnyCodable(res.mapValues { $0.value })
            }

        case "menu_click":
            guard let path = params.strings("path") else {
                throw DesktopError("invalid_params", "'path' array of menu titles is required")
            }
            return try withAIActivity("Menu \(path.joined(separator: " > "))") {
                let res = try AccessibilityEngine.shared.clickMenuBar(
                    app: params.string("app"),
                    pid: params.int32("pid"),
                    path: path
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "type_text":
            guard let text = params.string("text") else {
                throw DesktopError("invalid_params", "'text' is required")
            }
            return try withAIActivity("Type text") {
                let res = try InputEngine.shared.typeText(
                    text: text,
                    ref: params.string("ref"),
                    clear: params.bool("clear") ?? false,
                    pressEnter: params.bool("press_enter") ?? false,
                    method: params.string("method") ?? "auto",
                    allowProtected: params.bool("allow_protected") ?? false
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "press_key":
            guard let key = params.string("key") else {
                throw DesktopError("invalid_params", "'key' is required")
            }
            return try withAIActivity("Key \(key)") {
                let res = try InputEngine.shared.pressKey(
                    key: key,
                    modifiers: params.strings("modifiers"),
                    allowProtected: params.bool("allow_protected") ?? false
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "scroll":
            return try withAIActivity("Scroll") {
                let res = try InputEngine.shared.scroll(
                    dx: params.double("dx") ?? 0,
                    dy: params.double("dy") ?? 0,
                    ref: params.string("ref"),
                    x: params.double("x"),
                    y: params.double("y"),
                    coordSpace: params.string("coord_space") ?? "global",
                    windowId: params.uint32("window_id")
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "drag":
            guard let fx = params.double("from_x"), let fy = params.double("from_y"),
                  let tx = params.double("to_x"), let ty = params.double("to_y") else {
                throw DesktopError("invalid_params", "from_x, from_y, to_x, to_y are required")
            }
            return try withAIActivity("Drag") {
                let res = try InputEngine.shared.drag(
                    fromX: fx, fromY: fy, toX: tx, toY: ty,
                    coordSpace: params.string("coord_space") ?? "global",
                    windowId: params.uint32("window_id"),
                    durationMs: params.int("duration_ms") ?? 220,
                    restoreCursor: params.bool("restore_cursor") ?? true
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "mouse_down":
            return try withAIActivity("Mouse down") {
                let res = try InputEngine.shared.mouseButtonState(
                    isDown: true,
                    ref: params.string("ref"),
                    x: params.double("x"),
                    y: params.double("y"),
                    coordSpace: params.string("coord_space") ?? "global",
                    button: params.string("button") ?? "left",
                    modifiers: params.strings("modifiers"),
                    windowId: params.uint32("window_id")
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "mouse_up":
            return try withAIActivity("Mouse up") {
                let res = try InputEngine.shared.mouseButtonState(
                    isDown: false,
                    ref: params.string("ref"),
                    x: params.double("x"),
                    y: params.double("y"),
                    coordSpace: params.string("coord_space") ?? "global",
                    button: params.string("button") ?? "left",
                    modifiers: params.strings("modifiers"),
                    windowId: params.uint32("window_id")
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "key_down":
            guard let key = params.string("key") else {
                throw DesktopError("invalid_params", "'key' is required")
            }
            return try withAIActivity("Key down \(key)") {
                let res = try InputEngine.shared.keyState(
                    isDown: true,
                    key: key,
                    modifiers: params.strings("modifiers"),
                    allowProtected: params.bool("allow_protected") ?? false
                )
                return AnyCodable(res.mapValues { $0.value })
            }

        case "key_up":
            guard let key = params.string("key") else {
                throw DesktopError("invalid_params", "'key' is required")
            }
            return try withAIActivity("Key up \(key)") {
                let res = try InputEngine.shared.keyState(isDown: false, key: key, modifiers: params.strings("modifiers"))
                return AnyCodable(res.mapValues { $0.value })
            }

        case "cursor_get":
            let res = InputEngine.shared.getCursorPosition()
            return AnyCodable(res.mapValues { $0.value })

        case "cursor_restore":
            guard let x = params.double("x"), let y = params.double("y") else {
                throw DesktopError("invalid_params", "'x' and 'y' are required")
            }
            let res = InputEngine.shared.restoreCursorPosition(x: x, y: y)
            return AnyCodable(res.mapValues { $0.value })

        case "hud_status":
            let text = params.string("text") ?? "AGY · Working"
            OverlayManager.shared.updateStatus(text)
            SafetyMonitor.shared.setLastAction(text)
            return AnyCodable(["ok": true, "text": text])

        case "clipboard_get":
            let res = InputEngine.shared.clipboardGet()
            return AnyCodable(res.mapValues { $0.value })

        case "clipboard_set":
            guard let text = params.string("text") else {
                throw DesktopError("invalid_params", "'text' is required")
            }
            let res = InputEngine.shared.clipboardSet(text)
            return AnyCodable(res.mapValues { $0.value })

        case "batch":
            guard let rawActions = params.array("actions") else {
                throw DesktopError("invalid_params", "'actions' array is required")
            }
            let parsed = rawActions.compactMap { $0.dictValue }
            guard parsed.count == rawActions.count else {
                throw DesktopError("invalid_params", "Each entry in 'actions' must be an object")
            }
            return try withAIActivity("Batch (\(parsed.count) steps)") {
                let res = try InputEngine.shared.executeBatch(parsed)
                return AnyCodable(res.mapValues { $0.value })
            }

        default:
            throw DesktopError("unknown_method", "Unknown RPC method '\(method)'")
        }
    }

    private func withAIActivity(_ label: String, _ block: () throws -> AnyCodable) throws -> AnyCodable {
        SafetyMonitor.shared.beginActivity(label)
        defer {
            SafetyMonitor.shared.endActivity()
            OverlayManager.shared.endActivity(fadeAfter: 6.0)
        }
        return try block()
    }
}
