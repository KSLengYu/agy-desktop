import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

final class InputEngine {
    static let shared = InputEngine()

    private let eventSource = CGEventSource(stateID: .hidSystemState)
    // Main-thread guarded clipboard restore state
    private var pasteGeneration: Int = 0
    private var pendingSavedClipboard: [[(NSPasteboard.PasteboardType, Data)]]?
    private init() {}

    // MARK: - Helpers

    private let protectedBundleIds: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.mitchellh.ghostty",
        "com.google.antigravity",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92"
    ]

    private let protectedAppNames: [String] = [
        "terminal", "终端", "iterm2", "antigravity", "visual studio code", "cursor", "warp", "ghostty", "kitty"
    ]

    private func isProtectedApp(_ app: NSRunningApplication) -> (Bool, String) {
        let bid = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? ""
        let nameLower = name.lowercased()
        let hit = protectedBundleIds.contains(bid) || protectedAppNames.contains(where: { nameLower == $0 || nameLower.contains($0) })
        return (hit, name.isEmpty ? bid : name)
    }

    private func ensureNotProtectedApp(allowProtected: Bool, targetPid: Int32? = nil, checkFrontmost: Bool = true) throws {
        guard AgyConfigStore.shared.protectTerminals && !allowProtected else { return }
        var checkedTarget = false
        if let pid = targetPid, let targetApp = NSRunningApplication(processIdentifier: pid) {
            checkedTarget = true
            let (blocked, label) = isProtectedApp(targetApp)
            if blocked {
                throw DesktopError(
                    "protected_app_blocked",
                    "Keyboard input into protected Terminal/IDE '\(label)' is blocked to prevent self-injection. Pass allow_protected=true or disable 'Protect Terminals & IDEs from Typing' in AgyDesktop menu bar."
                )
            }
        }
        guard checkFrontmost || !checkedTarget else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let (blocked, label) = isProtectedApp(front)
        if blocked {
            throw DesktopError(
                "protected_app_blocked",
                "Keyboard input into protected Terminal/IDE '\(label)' is blocked to prevent self-injection. Pass allow_protected=true or disable 'Protect Terminals & IDEs from Typing' in AgyDesktop menu bar."
            )
        }
    }

    private func ensureNotPaused() throws {
        if SafetyMonitor.shared.isPaused {
            let reason = SafetyMonitor.shared.pauseReason ?? "Paused"
            throw DesktopError("paused", "AI control is paused (\(reason)). Resume via AgyDesktop menu bar or HUD before sending input.")
        }
    }

    private func interruptibleSleep(_ seconds: Double) throws {
        let end = CFAbsoluteTimeGetCurrent() + seconds
        while CFAbsoluteTimeGetCurrent() < end {
            try ensureNotPaused()
            let remaining = end - CFAbsoluteTimeGetCurrent()
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(0.02, remaining))
        }
    }

    private func tag(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: AGY_EVENT_MAGIC)
    }

    private func parseModifiers(_ mods: [String]?) -> CGEventFlags {
        var flags: CGEventFlags = []
        guard let mods else { return flags }
        for raw in mods {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                break
            }
        }
        return flags
    }

    private func resolveTarget(
        ref: String?,
        x: Double?,
        y: Double?,
        coordSpace: String?,
        windowId: UInt32?
    ) throws -> (point: CGPoint, record: AXElementRecord?, ocrRecord: OCRElementRecord?, windowBounds: CGRect?, windowId: UInt32?, pid: Int32?) {
        if let ref, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("o"), let ocrRec = OCREngine.shared.resolveRef(trimmed) {
                return (CGPoint(x: ocrRec.frame.midX, y: ocrRec.frame.midY), nil, ocrRec, ocrRec.windowBounds, ocrRec.windowId, ocrRec.pid)
            }
            do {
                let rec = try AccessibilityEngine.shared.resolveRef(trimmed)
                return (CGPoint(x: rec.frame.midX, y: rec.frame.midY), rec, nil, rec.windowBounds, rec.windowId, rec.pid)
            } catch let err as DesktopError where err.code == "stale_ref" {
                throw err
            } catch {
                // Fall through to OCR lookup for non-AX refs
            }
            if let ocrRec = OCREngine.shared.resolveRef(trimmed) {
                return (CGPoint(x: ocrRec.frame.midX, y: ocrRec.frame.midY), nil, ocrRec, ocrRec.windowBounds, ocrRec.windowId, ocrRec.pid)
            }
            throw DesktopError("ref_not_found", "Element ref '\(trimmed)' not found in current snapshot (AX or OCR). Call desktop_snapshot first.")
        }
        guard let x, let y else {
            throw DesktopError("invalid_params", "Either 'ref' or numeric 'x' and 'y' must be provided")
        }
        let space = (coordSpace ?? "global").lowercased()
        let pt: CGPoint
        var winBounds: CGRect?
        let resolvedWid = windowId
        var resolvedPid: Int32?

        if let wid = windowId, let w = WindowManager.shared.findWindow(windowId: wid) {
            winBounds = w.bounds.cgRect
            resolvedPid = w.pid
        }

        switch space {
        case "image":
            pt = try ScreenCaptureEngine.shared.resolveImagePoint(x: x, y: y)
        case "window":
            guard let wb = winBounds else {
                throw DesktopError("invalid_params", "coord_space='window' requires a valid window_id")
            }
            pt = CGPoint(x: wb.origin.x + CGFloat(x), y: wb.origin.y + CGFloat(y))
        default:
            pt = CGPoint(x: CGFloat(x), y: CGFloat(y))
        }

        return (pt, nil, nil, winBounds, resolvedWid, resolvedPid)
    }

    private func appPrefix(for pid: Int32?) -> String {
        guard let pid, let name = NSRunningApplication(processIdentifier: pid)?.localizedName, !name.isEmpty else {
            return "AGY"
        }
        return "AGY · \(name.prefix(12))"
    }

    // MARK: - Click & Hover

    func click(
        ref: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        coordSpace: String? = "global",
        button: String = "left",
        count: Int = 1,
        modifiers: [String]? = nil,
        mode: String = "auto",
        windowId: UInt32? = nil,
        restoreCursor: Bool = true,
        holdMs: Int = 0,
        fastTiming: Bool = false
    ) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        try AccessibilityEngine.shared.requireTrusted()

        let resolved = try resolveTarget(ref: ref, x: x, y: y, coordSpace: coordSpace, windowId: windowId)
        let btnLower = button.lowercased()
        let clickCount = max(1, min(3, count))
        let clampedHoldMs = max(0, min(5000, holdMs))
        let modList = modifiers ?? []
        let flags = parseModifiers(modList)
        let modeLower = mode.lowercased()
        let pt = resolved.point
        let prefix = appPrefix(for: resolved.pid)
        let targetFrame = resolved.record?.frame ?? resolved.ocrRecord?.frame
        let targetLabel = resolved.record?.label ?? resolved.ocrRecord?.text ?? ""
        let targetRef = resolved.record?.ref ?? resolved.ocrRecord?.ref ?? ""

        if let wb = resolved.windowBounds {
            OverlayManager.shared.setWindowGlow(wb)
        }

        // Strategy 1: Zero-wait AXPress (true background click) for native elements when not long-pressing
        if clampedHoldMs == 0,
           (modeLower == "auto" || modeLower == "background"),
           let rec = resolved.record,
           btnLower == "left",
           clickCount == 1,
           modList.isEmpty,
           (modeLower == "background" || !rec.inWebArea),
           rec.actions.contains(kAXPressAction as String) {
            let shortLabel = rec.label.isEmpty ? rec.ref : String(rec.label.prefix(24))
            OverlayManager.shared.updateStatus("\(prefix) · AXPress \(shortLabel)")
            OverlayManager.shared.moveCursor(to: pt, label: "AGY · AX \(shortLabel)", duration: 0.10)
            let err = AXUIElementPerformAction(rec.axElement, kAXPressAction as CFString)
            if err == .success {
                OverlayManager.shared.showClickRipple(at: pt, elementRectQuartz: rec.frame, style: "ax")
                return [
                    "ok": AnyCodable(true),
                    "method": AnyCodable("ax_press"),
                    "ref": AnyCodable(rec.ref),
                    "x": AnyCodable(Double(pt.x)),
                    "y": AnyCodable(Double(pt.y))
                ]
            }
        }

        // Strategy 2: CGEvent.postToPid for strict background mode (when not long-pressing)
        if clampedHoldMs == 0, modeLower == "background", let pid = resolved.pid {
            OverlayManager.shared.updateStatus("\(prefix) · bg click")
            OverlayManager.shared.moveCursor(to: pt, label: "AGY · BG Click", duration: 0.10)
            postMouseClicks(at: pt, button: btnLower, count: clickCount, flags: flags, targetPid: pid)
            OverlayManager.shared.showClickRipple(at: pt, elementRectQuartz: targetFrame, style: "ax")
            return [
                "ok": AnyCodable(true),
                "method": AnyCodable("post_to_pid"),
                "ref": AnyCodable(targetRef),
                "x": AnyCodable(Double(pt.x)),
                "y": AnyCodable(Double(pt.y))
            ]
        }

        // Strategy 3: Foreground CGEventPost (skip redundant focus/wait when target app already frontmost)
        if let wid = resolved.windowId {
            let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if resolved.pid == nil || resolved.pid != frontPid {
                _ = try? WindowManager.shared.focusWindow(windowId: wid)
                try interruptibleSleep(0.04)
            }
        }

        let savedPos = CGEvent(source: nil)?.location
        let actionVerb = clampedHoldMs > 0 ? "Hold \(clampedHoldMs)ms" : (btnLower == "right" ? "Right-click" : "Clicking")
        let labelText = !targetLabel.isEmpty ? "\(actionVerb) \"\(targetLabel.prefix(20))\"" : "\(actionVerb) \(Int(pt.x)),\(Int(pt.y))"
        OverlayManager.shared.updateStatus("\(prefix) · \(labelText)")
        let glideSec = fastTiming ? 0.045 : 0.065
        OverlayManager.shared.moveCursor(to: pt, label: "AGY · \(labelText)", duration: glideSec)
        try interruptibleSleep(glideSec)

        if clampedHoldMs > 0 {
            try postStationaryHold(at: pt, button: btnLower, flags: flags, holdMs: clampedHoldMs)
        } else {
            postMouseClicks(at: pt, button: btnLower, count: clickCount, flags: flags, targetPid: nil)
            OverlayManager.shared.showClickRipple(
                at: pt,
                elementRectQuartz: targetFrame,
                style: btnLower == "right" ? "right" : "left"
            )
            try interruptibleSleep(0.012)
        }

        if restoreCursor, let saved = savedPos {
            SafetyMonitor.shared.recordWarp()
            CGWarpMouseCursorPosition(saved)
        }

        return [
            "ok": AnyCodable(true),
            "method": AnyCodable(clampedHoldMs > 0 ? "cgevent_hold" : (resolved.ocrRecord != nil ? "ocr_cgevent_foreground" : "cgevent_foreground")),
            "ref": AnyCodable(targetRef),
            "x": AnyCodable(Double(pt.x)),
            "y": AnyCodable(Double(pt.y)),
            "hold_ms": AnyCodable(clampedHoldMs)
        ]
    }

    private func postStationaryHold(at pt: CGPoint, button: String, flags: CGEventFlags, holdMs: Int) throws {
        let downType: CGEventType
        let upType: CGEventType
        let cgButton: CGMouseButton
        switch button {
        case "right":
            downType = .rightMouseDown; upType = .rightMouseUp; cgButton = .right
        case "middle", "center":
            downType = .otherMouseDown; upType = .otherMouseUp; cgButton = .center
        default:
            downType = .leftMouseDown; upType = .leftMouseUp; cgButton = .left
        }

        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: cgButton) {
            tag(move)
            move.post(tap: .cghidEventTap)
        }
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: downType, mouseCursorPosition: pt, mouseButton: cgButton) {
            down.flags = flags
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            tag(down)
            down.post(tap: .cghidEventTap)
        }
        let durationSec = Double(holdMs) / 1000.0
        OverlayManager.shared.showHoldPulse(at: pt, duration: durationSec)
        do {
            try interruptibleSleep(durationSec)
        } catch {
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: pt, mouseButton: cgButton) {
                up.flags = flags
                tag(up)
                up.post(tap: .cghidEventTap)
            }
            throw error
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: pt, mouseButton: cgButton) {
            up.flags = flags
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            tag(up)
            up.post(tap: .cghidEventTap)
        }
        OverlayManager.shared.showClickRipple(at: pt, style: button == "right" ? "right" : "left")
        try interruptibleSleep(0.04)
    }

    func hover(
        ref: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        coordSpace: String? = "global",
        windowId: UInt32? = nil
    ) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        try AccessibilityEngine.shared.requireTrusted()

        let resolved = try resolveTarget(ref: ref, x: x, y: y, coordSpace: coordSpace, windowId: windowId)
        let pt = resolved.point
        if let wb = resolved.windowBounds {
            OverlayManager.shared.setWindowGlow(wb)
        }
        OverlayManager.shared.updateStatus("AGY · Hover \(Int(pt.x)),\(Int(pt.y))")
        OverlayManager.shared.moveCursor(to: pt, label: "AGY · Hover", duration: 0.10)

        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            tag(move)
            move.post(tap: .cghidEventTap)
        }

        return [
            "ok": AnyCodable(true),
            "x": AnyCodable(Double(pt.x)),
            "y": AnyCodable(Double(pt.y))
        ]
    }

    private func postMouseClicks(at pt: CGPoint, button: String, count: Int, flags: CGEventFlags, targetPid: Int32?) {
        let downType: CGEventType
        let upType: CGEventType
        let cgButton: CGMouseButton

        switch button {
        case "right":
            downType = .rightMouseDown
            upType = .rightMouseUp
            cgButton = .right
        case "middle", "center":
            downType = .otherMouseDown
            upType = .otherMouseUp
            cgButton = .center
        default:
            downType = .leftMouseDown
            upType = .leftMouseUp
            cgButton = .left
        }

        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: cgButton) {
            tag(move)
            if let pid = targetPid {
                move.postToPid(pid)
            } else {
                move.post(tap: .cghidEventTap)
            }
        }

        for i in 1...count {
            if let down = CGEvent(mouseEventSource: eventSource, mouseType: downType, mouseCursorPosition: pt, mouseButton: cgButton) {
                down.flags = flags
                down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                tag(down)
                if let pid = targetPid {
                    down.postToPid(pid)
                } else {
                    down.post(tap: .cghidEventTap)
                }
            }
            Thread.sleep(forTimeInterval: 0.010)
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: pt, mouseButton: cgButton) {
                up.flags = flags
                up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                tag(up)
                if let pid = targetPid {
                    up.postToPid(pid)
                } else {
                    up.post(tap: .cghidEventTap)
                }
            }
            if i < count {
                Thread.sleep(forTimeInterval: 0.035)
            }
        }
    }

    // MARK: - Text Input & Keys

    func typeText(
        text: String,
        ref: String? = nil,
        clear: Bool = false,
        pressEnter: Bool = false,
        method: String = "auto",
        allowProtected: Bool = false
    ) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        try AccessibilityEngine.shared.requireTrusted()

        let methodLower = method.lowercased()

        // Try strict background AXSetValue if requested
        if methodLower == "background", let ref, !clear, !pressEnter {
            let rec = try? AccessibilityEngine.shared.resolveRef(ref)
            try ensureNotProtectedApp(allowProtected: allowProtected, targetPid: rec?.pid, checkFrontmost: rec?.pid == nil)
            if AccessibilityEngine.shared.setElementValue(ref: ref, value: text) {
                if let rec {
                    let center = CGPoint(x: rec.frame.midX, y: rec.frame.midY)
                    OverlayManager.shared.moveCursor(to: center, label: "AGY · SetValue", duration: 0.14)
                    OverlayManager.shared.showClickRipple(at: center, elementRectQuartz: rec.frame, style: "ax")
                }
                return ["ok": AnyCodable(true), "method": AnyCodable("ax_set_value")]
            }
        }

        // Focus target ref if provided (skip click if already focused and not clearing)
        if let ref, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if clear || !AccessibilityEngine.shared.isElementFocused(ref: ref) {
                _ = try click(ref: ref, mode: "foreground", restoreCursor: true, fastTiming: true)
                try interruptibleSleep(0.04)
            }
        }

        try ensureNotProtectedApp(allowProtected: allowProtected)

        if clear {
            sendKey(keyCode: 0, flags: .maskCommand) // Cmd+A
            try interruptibleSleep(0.05)
            sendKey(keyCode: 51, flags: []) // Delete
            try interruptibleSleep(0.05)
        }

        let hasNonASCII = text.unicodeScalars.contains { !$0.isASCII }
        let hasNewline = text.contains("\n") || text.contains("\r")
        let usePaste = (methodLower == "paste") || (methodLower == "auto" && (hasNonASCII || hasNewline || text.count > 20))

        OverlayManager.shared.updateStatus("AGY · Typing (\(text.count) chars)")

        let actualMethod: String
        if !text.isEmpty {
            if usePaste {
                try pasteWithClipboardPreserved(text)
                actualMethod = "paste_preserve_clipboard"
            } else {
                try typePhysicalASCIIOrUnicode(text)
                actualMethod = "physical_key_events"
            }
        } else {
            actualMethod = "none"
        }

        if pressEnter {
            try interruptibleSleep(0.05)
            sendKey(keyCode: 36, flags: []) // Return
        }

        return [
            "ok": AnyCodable(true),
            "method": AnyCodable(actualMethod),
            "length": AnyCodable(text.count),
            "pressed_enter": AnyCodable(pressEnter)
        ]
    }

    private func pasteWithClipboardPreserved(_ text: String) throws {
        // Guarded async restore: snapshot once if not pending, restore only if changeCount & generation match
        var gen = 0
        var expectedChangeCount = 0
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            self.pasteGeneration += 1
            gen = self.pasteGeneration
            if self.pendingSavedClipboard == nil {
                var savedItems: [[(NSPasteboard.PasteboardType, Data)]] = []
                if let items = pb.pasteboardItems {
                    for item in items {
                        var entries: [(NSPasteboard.PasteboardType, Data)] = []
                        for t in item.types {
                            if let data = item.data(forType: t) {
                                entries.append((t, data))
                            }
                        }
                        if !entries.isEmpty {
                            savedItems.append(entries)
                        }
                    }
                }
                self.pendingSavedClipboard = savedItems
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            expectedChangeCount = pb.changeCount
        }

        sendKey(keyCode: 9, flags: .maskCommand) // Cmd+V
        defer {
            let restoreGen = gen
            let restoreChangeCount = expectedChangeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self else { return }
                guard self.pasteGeneration == restoreGen else { return }
                let pb = NSPasteboard.general
                guard pb.changeCount == restoreChangeCount else {
                    self.pendingSavedClipboard = nil
                    return
                }
                let savedItems = self.pendingSavedClipboard ?? []
                self.pendingSavedClipboard = nil
                pb.clearContents()
                if !savedItems.isEmpty {
                    var newItems: [NSPasteboardItem] = []
                    for entries in savedItems {
                        let item = NSPasteboardItem()
                        for (t, data) in entries {
                            item.setData(data, forType: t)
                        }
                        newItems.append(item)
                    }
                    pb.writeObjects(newItems)
                }
            }
        }
        try interruptibleSleep(0.035)
    }

    private func typePhysicalASCIIOrUnicode(_ text: String) throws {
        for ch in text {
            try ensureNotPaused()
            if let mapped = asciiCharToKeyCode(ch) {
                let flags: CGEventFlags = mapped.shift ? .maskShift : []
                sendKey(keyCode: mapped.keyCode, flags: flags)
                Thread.sleep(forTimeInterval: 0.012)
            } else {
                let utf16 = Array(String(ch).utf16)
                var slice = utf16
                if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true) {
                    down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    tag(down)
                    down.post(tap: .cghidEventTap)
                }
                if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                    up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    tag(up)
                    up.post(tap: .cghidEventTap)
                }
                Thread.sleep(forTimeInterval: 0.012)
            }
        }
    }

    private func asciiCharToKeyCode(_ ch: Character) -> (keyCode: CGKeyCode, shift: Bool)? {
        if let base = asciiBaseKeyMap[ch] {
            return (base, false)
        }
        if let shifted = asciiShiftedKeyMap[ch] {
            return (shifted, true)
        }
        return nil
    }

    func pressKey(key: String, modifiers: [String]? = nil, allowProtected: Bool = false) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        try AccessibilityEngine.shared.requireTrusted()

        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let harmless = (normalized == "escape" || normalized == "esc" || normalized == "tab" || normalized == "up" || normalized == "down" || normalized == "left" || normalized == "right") && (modifiers?.isEmpty ?? true)
        if !harmless {
            try ensureNotProtectedApp(allowProtected: allowProtected)
        }
        guard let keyCode = keyCodeMap[normalized] else {
            throw DesktopError("unknown_key", "Unknown key name '\(key)'")
        }
        let flags = parseModifiers(modifiers)
        let modLabel = (modifiers ?? []).joined(separator: "+")
        let desc = modLabel.isEmpty ? key : "\(modLabel)+\(key)"
        OverlayManager.shared.updateStatus("AGY · Key \(desc)")
        sendKey(keyCode: keyCode, flags: flags)
        try interruptibleSleep(0.04)

        return [
            "ok": AnyCodable(true),
            "key": AnyCodable(key),
            "modifiers": AnyCodable(modifiers ?? [])
        ]
    }

    private func sendKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true) {
            down.flags = flags
            tag(down)
            down.post(tap: .cghidEventTap)
        }
        Thread.sleep(forTimeInterval: 0.02)
        if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
            up.flags = flags
            tag(up)
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Scroll & Drag

    func scroll(
        dx: Double = 0,
        dy: Double = 0,
        ref: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        coordSpace: String? = "global",
        windowId: UInt32? = nil,
        restoreCursor: Bool = true
    ) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        try AccessibilityEngine.shared.requireTrusted()

        let savedPos = CGEvent(source: nil)?.location
        var targetPt: CGPoint?
        if ref != nil || (x != nil && y != nil) {
            let resolved = try resolveTarget(ref: ref, x: x, y: y, coordSpace: coordSpace, windowId: windowId)
            targetPt = resolved.point
            if let wb = resolved.windowBounds {
                OverlayManager.shared.setWindowGlow(wb)
            }
            OverlayManager.shared.moveCursor(to: resolved.point, label: "AGY · Scroll", duration: 0.10)
            OverlayManager.shared.showClickRipple(at: resolved.point, style: "scroll")
            SafetyMonitor.shared.recordWarp()
            if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: resolved.point, mouseButton: .left) {
                tag(move)
                move.post(tap: .cghidEventTap)
            }
            try interruptibleSleep(0.015)
        }

        // Scroll in 2 crisp increments
        let steps = 2
        let stepY = Int32((dy / Double(steps)).rounded())
        let stepX = Int32((dx / Double(steps)).rounded())
        for _ in 0..<steps {
            try ensureNotPaused()
            if let ev = CGEvent(
                scrollWheelEvent2Source: eventSource,
                units: .pixel,
                wheelCount: 2,
                wheel1: stepY,
                wheel2: stepX,
                wheel3: 0
            ) {
                tag(ev)
                ev.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.010)
        }

        if restoreCursor, let saved = savedPos, targetPt != nil {
            SafetyMonitor.shared.recordWarp()
            CGWarpMouseCursorPosition(saved)
        }

        return [
            "ok": AnyCodable(true),
            "dx": AnyCodable(dx),
            "dy": AnyCodable(dy)
        ]
    }

    func drag(
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        coordSpace: String? = "global",
        windowId: UInt32? = nil,
        durationMs: Int = 220,
        restoreCursor: Bool = true
    ) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        try AccessibilityEngine.shared.requireTrusted()

        let startRes = try resolveTarget(ref: nil, x: fromX, y: fromY, coordSpace: coordSpace, windowId: windowId)
        let endRes = try resolveTarget(ref: nil, x: toX, y: toY, coordSpace: coordSpace, windowId: windowId)
        let p1 = startRes.point
        let p2 = endRes.point

        let savedPos = CGEvent(source: nil)?.location
        OverlayManager.shared.updateStatus("AGY · Dragging")
        OverlayManager.shared.moveCursor(to: p1, label: "AGY · Drag", duration: 0.08)
        try interruptibleSleep(0.04)

        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: p1, mouseButton: .left) {
            tag(move)
            move.post(tap: .cghidEventTap)
        }
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left) {
            tag(down)
            down.post(tap: .cghidEventTap)
        }

        let steps = 12
        let stepDelay = max(0.01, Double(max(120, min(2000, durationMs))) / 1000.0 / Double(steps))
        var currentPt = p1
        var released = false
        defer {
            if !released {
                if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: currentPt, mouseButton: .left) {
                    tag(up)
                    up.post(tap: .cghidEventTap)
                }
            }
        }
        for i in 1...steps {
            try ensureNotPaused()
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
            currentPt = pt
            OverlayManager.shared.moveCursor(to: pt, label: "AGY · Drag", duration: stepDelay)
            if let dragEv = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                tag(dragEv)
                dragEv.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: stepDelay)
        }

        released = true
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left) {
            tag(up)
            up.post(tap: .cghidEventTap)
        }
        OverlayManager.shared.showClickRipple(at: p2, style: "left")

        if restoreCursor, !SafetyMonitor.shared.isPaused, let saved = savedPos {
            SafetyMonitor.shared.recordWarp()
            CGWarpMouseCursorPosition(saved)
        }

        return [
            "ok": AnyCodable(true),
            "from": AnyCodable(["x": Double(p1.x), "y": Double(p1.y)]),
            "to": AnyCodable(["x": Double(p2.x), "y": Double(p2.y)])
        ]
    }

    // MARK: - Low-Level Mouse/Key Down & Up + Cursor Save/Restore

    func mouseButtonState(
        isDown: Bool,
        ref: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        coordSpace: String? = "global",
        button: String = "left",
        modifiers: [String]? = nil,
        windowId: UInt32? = nil
    ) throws -> [String: AnyCodable] {
        // Only press events are blocked when paused; release events must stay allowed to prevent stuck buttons.
        if isDown {
            try ensureNotPaused()
        }
        try AccessibilityEngine.shared.requireTrusted()

        let resolved = try resolveTarget(ref: ref, x: x, y: y, coordSpace: coordSpace, windowId: windowId)
        let pt = resolved.point
        let btnLower = button.lowercased()
        let flags = parseModifiers(modifiers)

        let evType: CGEventType
        let cgBtn: CGMouseButton
        switch btnLower {
        case "right":
            evType = isDown ? .rightMouseDown : .rightMouseUp
            cgBtn = .right
        case "middle", "center":
            evType = isDown ? .otherMouseDown : .otherMouseUp
            cgBtn = .center
        default:
            evType = isDown ? .leftMouseDown : .leftMouseUp
            cgBtn = .left
        }

        // When releasing a held button while paused, only post the release event without moving the cursor or HUD.
        if !(!isDown && SafetyMonitor.shared.isPaused) {
            OverlayManager.shared.moveCursor(to: pt, label: isDown ? "AGY · Down" : "AGY · Up", duration: 0.08)
            if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: cgBtn) {
                tag(move)
                move.post(tap: .cghidEventTap)
            }
        }
        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: evType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.flags = flags
            ev.setIntegerValueField(.mouseEventClickState, value: 1)
            tag(ev)
            ev.post(tap: .cghidEventTap)
        }
        if isDown {
            OverlayManager.shared.showClickRipple(at: pt, style: btnLower == "right" ? "right" : "left")
        }
        return [
            "ok": AnyCodable(true),
            "state": AnyCodable(isDown ? "down" : "up"),
            "button": AnyCodable(btnLower),
            "x": AnyCodable(Double(pt.x)),
            "y": AnyCodable(Double(pt.y))
        ]
    }

    func keyState(isDown: Bool, key: String, modifiers: [String]? = nil, allowProtected: Bool = false) throws -> [String: AnyCodable] {
        // Allow key_up while paused so emergency stop cleanup can release held keys.
        if isDown {
            try ensureNotPaused()
        }
        try AccessibilityEngine.shared.requireTrusted()
        if isDown {
            let norm = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let harmless = (norm == "escape" || norm == "esc" || norm == "tab" || norm == "up" || norm == "down" || norm == "left" || norm == "right") && (modifiers?.isEmpty ?? true)
            if !harmless {
                try ensureNotProtectedApp(allowProtected: allowProtected)
            }
        }

        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let keyCode = keyCodeMap[normalized] else {
            throw DesktopError("unknown_key", "Unknown key name '\(key)'")
        }
        let flags = parseModifiers(modifiers)
        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: isDown) {
            ev.flags = flags
            tag(ev)
            ev.post(tap: .cghidEventTap)
        }
        return [
            "ok": AnyCodable(true),
            "state": AnyCodable(isDown ? "down" : "up"),
            "key": AnyCodable(key),
            "modifiers": AnyCodable(modifiers ?? [])
        ]
    }

    func getCursorPosition() -> [String: AnyCodable] {
        let loc = CGEvent(source: nil)?.location ?? .zero
        return [
            "ok": AnyCodable(true),
            "x": AnyCodable(Double(loc.x)),
            "y": AnyCodable(Double(loc.y))
        ]
    }

    func restoreCursorPosition(x: Double, y: Double) -> [String: AnyCodable] {
        let pt = CGPoint(x: x, y: y)
        SafetyMonitor.shared.recordWarp()
        CGWarpMouseCursorPosition(pt)
        return [
            "ok": AnyCodable(true),
            "x": AnyCodable(x),
            "y": AnyCodable(y)
        ]
    }

    // MARK: - Clipboard

    func clipboardGet() -> [String: AnyCodable] {
        var text = ""
        DispatchQueue.main.sync {
            text = NSPasteboard.general.string(forType: .string) ?? ""
        }
        return ["text": AnyCodable(text)]
    }

    func clipboardSet(_ text: String) -> [String: AnyCodable] {
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        return ["ok": AnyCodable(true), "length": AnyCodable(text.count)]
    }

    // MARK: - Batch (Single Cursor Restore)

    func executeBatch(_ actions: [[String: AnyCodable]]) throws -> [String: AnyCodable] {
        try ensureNotPaused()
        let batchSavedPos = CGEvent(source: nil)?.location
        var didMoveMouse = false
        defer {
            if didMoveMouse, !SafetyMonitor.shared.isPaused, let saved = batchSavedPos {
                SafetyMonitor.shared.recordWarp()
                CGWarpMouseCursorPosition(saved)
            }
        }

        var results: [AnyCodable] = []

        for (idx, step) in actions.enumerated() {
            try ensureNotPaused()
            let op = (step.string("op") ?? step.string("action") ?? "").lowercased()
            let out: [String: AnyCodable]
            switch op {
            case "click":
                out = try click(
                    ref: step.string("ref"),
                    x: step.double("x"),
                    y: step.double("y"),
                    coordSpace: step.string("coord_space") ?? "global",
                    button: step.string("button") ?? "left",
                    count: step.int("count") ?? 1,
                    modifiers: step.strings("modifiers"),
                    mode: step.string("mode") ?? "auto",
                    windowId: step.uint32("window_id"),
                    restoreCursor: false,
                    holdMs: step.int("hold_ms") ?? 0,
                    fastTiming: true
                )
                if let m = out.string("method"), m.contains("cgevent") {
                    didMoveMouse = true
                }
            case "hover":
                out = try hover(
                    ref: step.string("ref"),
                    x: step.double("x"),
                    y: step.double("y"),
                    coordSpace: step.string("coord_space") ?? "global",
                    windowId: step.uint32("window_id")
                )
                didMoveMouse = true
            case "type", "type_text":
                guard let text = step.string("text") else {
                    throw DesktopError("invalid_params", "batch step \(idx) 'type' requires 'text'")
                }
                out = try typeText(
                    text: text,
                    ref: step.string("ref"),
                    clear: step.bool("clear") ?? false,
                    pressEnter: step.bool("press_enter") ?? false,
                    method: step.string("method") ?? "auto",
                    allowProtected: step.bool("allow_protected") ?? false
                )
            case "key", "press_key":
                guard let key = step.string("key") else {
                    throw DesktopError("invalid_params", "batch step \(idx) 'key' requires 'key'")
                }
                out = try pressKey(key: key, modifiers: step.strings("modifiers"), allowProtected: step.bool("allow_protected") ?? false)
            case "scroll":
                out = try scroll(
                    dx: step.double("dx") ?? 0,
                    dy: step.double("dy") ?? 0,
                    ref: step.string("ref"),
                    x: step.double("x"),
                    y: step.double("y"),
                    coordSpace: step.string("coord_space") ?? "global",
                    windowId: step.uint32("window_id"),
                    restoreCursor: false
                )
                if step.string("ref") != nil || (step.double("x") != nil && step.double("y") != nil) {
                    didMoveMouse = true
                }
            case "drag":
                guard let fx = step.double("from_x"), let fy = step.double("from_y"),
                      let tx = step.double("to_x"), let ty = step.double("to_y") else {
                    throw DesktopError("invalid_params", "batch step \(idx) 'drag' requires from_x, from_y, to_x, to_y")
                }
                out = try drag(
                    fromX: fx, fromY: fy, toX: tx, toY: ty,
                    coordSpace: step.string("coord_space") ?? "global",
                    windowId: step.uint32("window_id"),
                    durationMs: step.int("duration_ms") ?? 220,
                    restoreCursor: false
                )
                didMoveMouse = true
            case "wait", "sleep":
                let ms = max(0, min(10_000, step.int("ms") ?? 300))
                try interruptibleSleep(Double(ms) / 1000.0)
                out = ["ok": AnyCodable(true), "waited_ms": AnyCodable(ms)]
            case "menu_click":
                guard let path = step.strings("path") else {
                    throw DesktopError("invalid_params", "batch step \(idx) 'menu_click' requires 'path' array")
                }
                out = try AccessibilityEngine.shared.clickMenuBar(
                    app: step.string("app"),
                    pid: step.int32("pid"),
                    path: path
                )
            case "ax_action":
                guard let ref = step.string("ref"), let axAct = step.string("ax_action") ?? step.string("name") else {
                    throw DesktopError("invalid_params", "batch step \(idx) 'ax_action' requires 'ref' and 'ax_action'")
                }
                out = try AccessibilityEngine.shared.performAXAction(ref: ref, action: axAct)
            case "focus":
                let win = try WindowManager.shared.focusWindow(
                    windowId: step.uint32("window_id"),
                    pid: step.int32("pid"),
                    app: step.string("app")
                )
                out = ["ok": AnyCodable(true), "window_id": AnyCodable(Int(win.windowId)), "app": AnyCodable(win.app)]
            default:
                throw DesktopError("unknown_batch_op", "Unsupported batch op '\(op)' at index \(idx)")
            }

            var entry = out.mapValues { $0.value }
            entry["step"] = idx
            entry["op"] = op
            results.append(AnyCodable(entry))
        }

        return [
            "ok": AnyCodable(true),
            "completed": AnyCodable(results.count),
            "results": AnyCodable(results.map { $0.value })
        ]
    }

    // MARK: - US-ANSI KeyCode Tables

    private let asciiBaseKeyMap: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
        "i": 34, "p": 35, "l": 37, "j": 38, "'": 39,
        "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        " ": 49, "`": 50
    ]

    private let asciiShiftedKeyMap: [Character: CGKeyCode] = [
        "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9,
        "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17,
        "!": 18, "@": 19, "#": 20, "$": 21, "^": 22, "%": 23, "+": 24, "(": 25,
        "&": 26, "_": 27, "*": 28, ")": 29, "}": 30, "O": 31, "U": 32, "{": 33,
        "I": 34, "P": 35, "L": 37, "J": 38, "\"": 39,
        "K": 40, ":": 41, "|": 42, "<": 43, "?": 44, "N": 45, "M": 46, ">": 47,
        "~": 50
    ]

    private let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
        "i": 34, "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39,
        "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53,
        "f17": 64, "f18": 79, "f19": 80, "f20": 90,
        "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103,
        "f13": 105, "f16": 106, "f14": 107, "f10": 109, "f12": 111, "f15": 113,
        "home": 115, "page_up": 116, "pageup": 116,
        "forward_delete": 117, "forwarddelete": 117,
        "f4": 118, "end": 119, "f2": 120, "page_down": 121, "pagedown": 121, "f1": 122,
        "left": 123, "right": 124, "down": 125, "up": 126
    ]
}
