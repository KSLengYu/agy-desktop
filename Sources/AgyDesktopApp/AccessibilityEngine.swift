import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct AXElementRecord {
    let ref: String
    let snapshotId: String
    let axElement: AXUIElement
    let pid: Int32
    let windowId: UInt32
    let windowBounds: CGRect
    let frame: CGRect
    let role: String
    let subrole: String?
    let label: String
    let actions: [String]
    let inWebArea: Bool
    let isSecure: Bool
}

private struct AXElementKey: Hashable {
    let element: AXUIElement

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

final class AccessibilityEngine {
    static let shared = AccessibilityEngine()

    private let lock = NSLock()
    private var snapshotCounter = 0
    private var currentSnapshotId: String?
    private var refMap: [String: AXElementRecord] = [:]
    private var lastSnapshotWindowId: UInt32?
    private var lastSnapshotLinesByKey: [String: String] = [:]

    private let getWindowFn: AXUIElementGetWindowFn? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
        "AXMenuItem", "AXMenuButton", "AXTab", "AXLink", "AXSlider",
        "AXDisclosureTriangle", "AXSegmentedControl", "AXRow", "AXCell",
        "AXOutlineRow", "AXRadioGroup", "AXIncrementor", "AXColorWell"
    ]

    private let containerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea",
        "AXList", "AXOutline", "AXTable", "AXToolbar", "AXTabGroup",
        "AXWebArea", "AXWindow", "AXPane", "AXUnknown", "AXDrawer", "AXSheet"
    ]

    private init() {}

    var activeSnapshotId: String? {
        lock.lock()
        defer { lock.unlock() }
        return currentSnapshotId
    }

    func requireTrusted() throws {
        if !AXIsProcessTrusted() {
            throw DesktopError(
                "accessibility_permission_required",
                "Accessibility permission is required. Click the AgyDesktop menu bar icon -> Grant Accessibility, or enable AgyDesktop in System Settings > Privacy & Security > Accessibility."
            )
        }
    }

    func resolveAXWindow(for win: WindowInfoDTO) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(win.pid)
        guard let windows = axAttribute(appEl, kAXWindowsAttribute as String) as? [AXUIElement], !windows.isEmpty else {
            return nil
        }

        // 1. Exact _AXUIElementGetWindow match
        if let fn = getWindowFn {
            for candidate in windows {
                var wid: CGWindowID = 0
                if fn(candidate, &wid) == .success && wid == win.windowId {
                    return candidate
                }
            }
        }

        // 2. Title + frame fallback
        let targetRect = win.bounds.cgRect
        var best: (AXUIElement, CGFloat)?
        for candidate in windows {
            let cTitle = (axAttribute(candidate, kAXTitleAttribute as String) as? String) ?? ""
            let cRect = axFrame(candidate) ?? .zero
            var score: CGFloat = 0
            if !win.title.isEmpty && cTitle == win.title { score += 100 }
            let dx = abs(cRect.origin.x - targetRect.origin.x)
            let dy = abs(cRect.origin.y - targetRect.origin.y)
            let dw = abs(cRect.width - targetRect.width)
            let dh = abs(cRect.height - targetRect.height)
            let delta = dx + dy + dw + dh
            score -= delta * 0.1
            if delta < 20 { score += 50 }
            if best == nil || score > best!.1 {
                best = (candidate, score)
            }
        }
        return best?.0 ?? windows.first
    }

    func snapshotUI(
        windowId: UInt32? = nil,
        pid: Int32? = nil,
        app: String? = nil,
        query: String? = nil,
        maxElements: Int = 150,
        maxDepth: Int = 12,
        includeText: Bool = true,
        ocr: String = "auto",
        diff: Bool = false,
        preCapturedImage: CGImage? = nil,
        preCapturedBounds: CGRect? = nil,
        updateDiffBaseline: Bool = true
    ) throws -> SnapshotResultDTO {
        try requireTrusted()

        guard let targetWindow = WindowManager.shared.findWindow(windowId: windowId, pid: pid, app: app) else {
            throw DesktopError("window_not_found", "No matching on-screen window found")
        }

        let ocrLower = ocr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let clampedMax = max(1, min(400, maxElements))
        let clampedDepth = max(1, min(25, maxDepth))
        let queryLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let winBounds = targetWindow.bounds.cgRect

        OCREngine.shared.clearRefs()

        lock.lock()
        snapshotCounter += 1
        let snapId = "s\(snapshotCounter)"
        lock.unlock()

        var records: [AXElementRecord] = []
        var dtos: [UIElementDTO] = []
        var secureRects: [CGRect] = []
        var truncated = false

        let axWindow = resolveAXWindow(for: targetWindow)
        if let axWindow {
            struct QueueNode {
                let element: AXUIElement
                let depth: Int
                let inWebArea: Bool
            }

            var queue: [QueueNode] = [QueueNode(element: axWindow, depth: 0, inWebArea: false)]
            var visited: Set<AXElementKey> = [AXElementKey(element: axWindow)]
            var head = 0
            var visitedCount = 0
            let maxVisited = 1200

            let metaAttrs = [
                kAXPositionAttribute as String,
                kAXSizeAttribute as String,
                kAXTitleAttribute as String,
                kAXDescriptionAttribute as String,
                kAXPlaceholderValueAttribute as String,
                kAXEnabledAttribute as String,
                kAXFocusedAttribute as String
            ]

            while head < queue.count {
                let node = queue[head]
                head += 1
                visitedCount += 1
                if visitedCount > maxVisited {
                    truncated = true
                    break
                }

                let el = node.element
                let rs = axMultipleAttributes(el, [kAXRoleAttribute as String, kAXSubroleAttribute as String])
                let role = (rs[kAXRoleAttribute as String] as? String) ?? "AXUnknown"
                let subrole = rs[kAXSubroleAttribute as String] as? String
                let nowInWeb = node.inWebArea || role == "AXWebArea"

                let isContainer = containerRoles.contains(role)
                let isInteractive = interactiveRoles.contains(role)
                let isText = (role == "AXStaticText")
                let isSecure = (role == "AXSecureTextField" || subrole == "AXSecureTextField")

                // Skip frame & metadata IPC completely on pure layout containers
                let needsInspection = node.depth > 0 && (!isContainer || isSecure)
                if needsInspection {
                    let attrs = axMultipleAttributes(el, metaAttrs)
                    let frame = extractFrame(from: attrs)
                    if isSecure, let frame, frame.width >= 2, frame.height >= 2 {
                        secureRects.append(frame)
                    }

                    if let frame, frame.width >= 2, frame.height >= 2 {
                        let visible = winBounds.width <= 1 || winBounds.height <= 1 || frame.intersects(winBounds.insetBy(dx: -8, dy: -8))
                        if visible {
                            let title = cleanString(attrs[kAXTitleAttribute as String] as? String)
                            let desc = cleanString(attrs[kAXDescriptionAttribute as String] as? String)
                            let placeholder = cleanString(attrs[kAXPlaceholderValueAttribute as String] as? String)
                            let value: String?
                            if isSecure {
                                value = "<redacted>"
                            } else if isInteractive || isText {
                                value = readSafeValue(el)
                            } else {
                                value = nil
                            }
                            let enabled = (attrs[kAXEnabledAttribute as String] as? Bool) ?? true
                            let focused = (attrs[kAXFocusedAttribute as String] as? Bool) ?? false

                            let primaryLabel = title ?? desc ?? placeholder ?? (isText ? value : nil) ?? ""

                            var actions: [String]?
                            let shouldEmit: Bool
                            if isInteractive {
                                shouldEmit = true
                            } else if isText && includeText {
                                shouldEmit = !(primaryLabel.isEmpty) && primaryLabel.count <= 140
                            } else if !isContainer && !primaryLabel.isEmpty {
                                let acts = readActions(el)
                                actions = acts
                                shouldEmit = acts.contains(kAXPressAction as String)
                            } else {
                                shouldEmit = false
                            }

                            if shouldEmit {
                                let matchesQuery: Bool
                                if let q = queryLower, !q.isEmpty {
                                    let haystack = [role, title ?? "", desc ?? "", placeholder ?? "", value ?? ""].joined(separator: " ").lowercased()
                                    matchesQuery = haystack.contains(q)
                                } else {
                                    matchesQuery = true
                                }

                                if matchesQuery {
                                    if records.count >= clampedMax {
                                        truncated = true
                                        break
                                    }
                                    let finalActions = actions ?? readActions(el)
                                    let ref = "e\(records.count + 1)"
                                    let record = AXElementRecord(
                                        ref: ref,
                                        snapshotId: snapId,
                                        axElement: el,
                                        pid: targetWindow.pid,
                                        windowId: targetWindow.windowId,
                                        windowBounds: winBounds,
                                        frame: frame,
                                        role: role,
                                        subrole: subrole,
                                        label: primaryLabel,
                                        actions: finalActions,
                                        inWebArea: nowInWeb,
                                        isSecure: isSecure
                                    )
                                    records.append(record)
                                    dtos.append(UIElementDTO(
                                        ref: ref,
                                        role: role,
                                        subrole: subrole,
                                        title: title,
                                        label: desc,
                                        value: isSecure ? "<redacted>" : trimValue(value),
                                        placeholder: placeholder,
                                        enabled: enabled,
                                        focused: focused,
                                        bounds: RectDTO(frame),
                                        actions: finalActions,
                                        inWebArea: nowInWeb
                                    ))
                                }
                            }
                        }
                    }
                }

                if node.depth < clampedDepth {
                    if let children = readChildren(el) {
                        for child in children {
                            let key = AXElementKey(element: child)
                            if visited.insert(key).inserted {
                                queue.append(QueueNode(element: child, depth: node.depth + 1, inWebArea: nowInWeb))
                            }
                        }
                    }
                }
            }
        } else if ocrLower == "off" || (preCapturedImage == nil && !ScreenCaptureEngine.shared.isScreenRecordingGranted()) {
            throw DesktopError("ax_window_not_found", "Could not inspect AXWindow for \(targetWindow.app). It may not expose accessibility elements.")
        }

        // Update active AX ref table
        var newMap: [String: AXElementRecord] = [:]
        for r in records {
            newMap[r.ref] = r
        }
        lock.lock()
        currentSnapshotId = snapId
        refMap = newMap
        lock.unlock()

        // Count meaningful AX elements (exclude tiny unlabelled traffic-light buttons)
        let meaningfulAXCount = dtos.filter { el in
            !(el.role == "AXButton" && el.title == nil && el.label == nil && el.bounds.width <= 22 && el.bounds.height <= 22)
        }.count

        let canCaptureOCR = (preCapturedImage != nil) || ScreenCaptureEngine.shared.isScreenRecordingGranted()
        let shouldRunOCR = (ocrLower == "always") || (ocrLower == "auto" && meaningfulAXCount < 8 && canCaptureOCR)
        var ocrUsed = false
        var ocrDTOs: [UIElementDTO] = []

        if shouldRunOCR && canCaptureOCR {
            let remaining = max(20, clampedMax - dtos.count)
            let ocrInput: (image: CGImage, captureBounds: CGRect)?
            if let img = preCapturedImage, let bounds = preCapturedBounds {
                ocrInput = (img, bounds)
            } else {
                ocrInput = try? ScreenCaptureEngine.shared.captureWindowForOCR(window: targetWindow)
            }
            if let captured = ocrInput {
                if let recognized = try? OCREngine.shared.recognize(
                    image: captured.image,
                    captureBounds: captured.captureBounds,
                    windowId: targetWindow.windowId,
                    pid: targetWindow.pid,
                    windowBounds: winBounds,
                    snapshotId: snapId,
                    excludedRects: secureRects,
                    query: query,
                    maxElements: remaining
                ) {
                    ocrUsed = true
                    ocrDTOs = recognized.dtos
                    dtos.append(contentsOf: ocrDTOs)
                }
            }
        }

        // Compute element signatures for optional incremental diff view
        var newLinesByKey: [String: String] = [:]
        var lineByRef: [String: String] = [:]
        var sigCount: [String: Int] = [:]
        for el in dtos {
            let shortRole = el.role.hasPrefix("AX") ? String(el.role.dropFirst(2)) : el.role
            let display = el.title ?? el.label ?? el.placeholder ?? ""
            let rx = Int((el.bounds.x / 4.0).rounded())
            let ry = Int((el.bounds.y / 4.0).rounded())
            let baseKey = "\(shortRole)|\(display.prefix(40))|\(rx),\(ry)"
            let n = (sigCount[baseKey] ?? 0) + 1
            sigCount[baseKey] = n
            let key = n == 1 ? baseKey : "\(baseKey)#\(n)"
            let formatted = formatElementLine(el)
            newLinesByKey[key] = formatted
            lineByRef[el.ref] = formatted
        }

        lock.lock()
        let prevWid = lastSnapshotWindowId
        let prevMap = lastSnapshotLinesByKey
        if updateDiffBaseline {
            lastSnapshotWindowId = targetWindow.windowId
            lastSnapshotLinesByKey = newLinesByKey
        }
        lock.unlock()

        let text: String
        if diff, prevWid == targetWindow.windowId, !prevMap.isEmpty {
            text = formatDiffSnapshotText(
                snapshotId: snapId,
                window: targetWindow,
                prevMap: prevMap,
                newMap: newLinesByKey,
                truncated: truncated
            )
        } else {
            text = formatSnapshotText(
                snapshotId: snapId,
                window: targetWindow,
                elements: dtos,
                truncated: truncated,
                ocrUsed: ocrUsed,
                ocrCount: ocrDTOs.count
            )
        }
        return SnapshotResultDTO(
            snapshotId: snapId,
            window: targetWindow,
            elementCount: dtos.count,
            truncated: truncated,
            ocrUsed: ocrUsed,
            elements: dtos,
            text: text
        )
    }

    func resolveRef(_ ref: String, verifyLive: Bool = true) throws -> AXElementRecord {
        let key = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        let stored = refMap[key]
        lock.unlock()

        guard let rec = stored else {
            throw DesktopError("ref_not_found", "Element ref '\(key)' not found in current snapshot. Call desktop_snapshot first.")
        }

        if verifyLive {
            var liveRoleVal: CFTypeRef?
            let roleErr = AXUIElementCopyAttributeValue(rec.axElement, kAXRoleAttribute as CFString, &liveRoleVal)
            if roleErr != .success {
                throw DesktopError("stale_ref", "Element ref '\(key)' no longer exists. Call desktop_snapshot again.")
            }
            let liveRole = (liveRoleVal as? String) ?? rec.role
            if liveRole != rec.role {
                throw DesktopError("stale_ref", "Element ref '\(key)' changed role (was \(rec.role) '\(rec.label)', now \(liveRole)). Call desktop_snapshot again.")
            }
            if !rec.label.isEmpty {
                var attrsToRead = [
                    kAXTitleAttribute as String,
                    kAXDescriptionAttribute as String,
                    kAXPlaceholderValueAttribute as String
                ]
                if rec.role == "AXStaticText" {
                    attrsToRead.append(kAXValueAttribute as String)
                }
                let liveAttrs = axMultipleAttributes(rec.axElement, attrsToRead)
                let liveTitle = cleanString(liveAttrs[kAXTitleAttribute as String] as? String)
                let liveDesc = cleanString(liveAttrs[kAXDescriptionAttribute as String] as? String)
                let livePlaceholder = cleanString(liveAttrs[kAXPlaceholderValueAttribute as String] as? String)
                let liveValue: String?
                if rec.role == "AXStaticText" {
                    if let s = liveAttrs[kAXValueAttribute as String] as? String {
                        liveValue = cleanString(s)
                    } else if let n = liveAttrs[kAXValueAttribute as String] as? NSNumber {
                        liveValue = n.stringValue
                    } else {
                        liveValue = nil
                    }
                } else {
                    liveValue = nil
                }
                let liveLabel = liveTitle ?? liveDesc ?? livePlaceholder ?? liveValue ?? ""
                if liveLabel != rec.label {
                    throw DesktopError("stale_ref", "Element ref '\(key)' changed label (was \(rec.role) '\(rec.label)', now '\(liveLabel)'). Call desktop_snapshot again.")
                }
            }
        }

        // Refresh live frame if still valid
        let liveFrame = axFrame(rec.axElement) ?? rec.frame
        let liveWinBounds = WindowManager.shared.findWindow(windowId: rec.windowId)?.bounds.cgRect ?? rec.windowBounds
        return AXElementRecord(
            ref: rec.ref,
            snapshotId: rec.snapshotId,
            axElement: rec.axElement,
            pid: rec.pid,
            windowId: rec.windowId,
            windowBounds: liveWinBounds,
            frame: liveFrame,
            role: rec.role,
            subrole: rec.subrole,
            label: rec.label,
            actions: rec.actions,
            inWebArea: rec.inWebArea,
            isSecure: rec.isSecure
        )
    }

    func performAXAction(ref: String, action: String) throws -> [String: AnyCodable] {
        try requireTrusted()
        let rec = try resolveRef(ref)
        let err = AXUIElementPerformAction(rec.axElement, action as CFString)
        if err != .success {
            throw DesktopError("ax_action_failed", "AX action '\(action)' failed on \(ref) with AXError \(err.rawValue)")
        }
        let center = CGPoint(x: rec.frame.midX, y: rec.frame.midY)
        OverlayManager.shared.moveCursor(to: center, label: "AGY · \(action)", duration: 0.16)
        OverlayManager.shared.showClickRipple(at: center, elementRectQuartz: rec.frame, style: "ax")
        return [
            "ref": AnyCodable(ref),
            "action": AnyCodable(action),
            "ok": AnyCodable(true),
            "role": AnyCodable(rec.role),
            "label": AnyCodable(rec.label)
        ]
    }

    func setElementValue(ref: String, value: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let rec = try? resolveRef(ref), !rec.isSecure else { return false }
        let err = AXUIElementSetAttributeValue(rec.axElement, kAXValueAttribute as CFString, value as CFString)
        return err == .success
    }

    func focusElement(ref: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let rec = try? resolveRef(ref) else { return false }
        return AXUIElementSetAttributeValue(rec.axElement, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    func clickMenuBar(app: String? = nil, pid: Int32? = nil, path: [String]) throws -> [String: AnyCodable] {
        try requireTrusted()
        guard !path.isEmpty else {
            throw DesktopError("invalid_params", "menu path array must not be empty")
        }

        let targetPid: Int32
        let targetAppName: String
        if let pid {
            targetPid = pid
            targetAppName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "PID \(pid)"
        } else if let win = WindowManager.shared.findWindow(app: app) {
            targetPid = win.pid
            targetAppName = win.app
        } else if let app, let found = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.lowercased().contains(app.lowercased()) == true ||
            $0.bundleIdentifier?.lowercased() == app.lowercased()
        }) {
            targetPid = found.processIdentifier
            targetAppName = found.localizedName ?? app
        } else {
            throw DesktopError("app_not_found", "Could not locate app for menu_click")
        }

        let appEl = AXUIElementCreateApplication(targetPid)
        guard let menuBarObj = axAttribute(appEl, kAXMenuBarAttribute as String),
              CFGetTypeID(menuBarObj) == AXUIElementGetTypeID() else {
            throw DesktopError("menu_bar_not_found", "App \(targetAppName) does not expose an AXMenuBar")
        }
        let menuBar = menuBarObj as! AXUIElement

        var currentContainer = menuBar
        var matchedTrail: [String] = []

        for (idx, segment) in path.enumerated() {
            let children = readChildren(currentContainer) ?? []
            guard let item = matchMenuItem(in: children, named: segment) else {
                let avail = children.compactMap { cleanString(axAttribute($0, kAXTitleAttribute as String) as? String) }
                throw DesktopError(
                    "menu_item_not_found",
                    "Menu item '\(segment)' not found under \(matchedTrail.isEmpty ? "MenuBar" : matchedTrail.joined(separator: " > ")). Available: \(avail.prefix(20).joined(separator: ", "))"
                )
            }

            let actualTitle = cleanString(axAttribute(item, kAXTitleAttribute as String) as? String) ?? segment
            matchedTrail.append(actualTitle)

            if idx == path.count - 1 {
                let err = AXUIElementPerformAction(item, kAXPressAction as CFString)
                if err != .success {
                    throw DesktopError("menu_press_failed", "AXPress failed on '\(actualTitle)' with AXError \(err.rawValue)")
                }
                if let frame = axFrame(item) {
                    OverlayManager.shared.showClickRipple(at: CGPoint(x: frame.midX, y: frame.midY), elementRectQuartz: frame, style: "ax")
                }
                return [
                    "app": AnyCodable(targetAppName),
                    "path": AnyCodable(matchedTrail),
                    "ok": AnyCodable(true)
                ]
            } else {
                // Step into submenu
                let subChildren = readChildren(item) ?? []
                if let menu = subChildren.first(where: { (axAttribute($0, kAXRoleAttribute as String) as? String) == "AXMenu" }) {
                    currentContainer = menu
                } else {
                    currentContainer = item
                }
            }
        }

        throw DesktopError("menu_item_not_found", "Empty menu traversal")
    }

    private func matchMenuItem(in items: [AXUIElement], named target: String) -> AXUIElement? {
        func normalize(_ s: String) -> String {
            s.replacingOccurrences(of: "…", with: "")
                .replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }
        let needle = normalize(target)
        let exact = items.first {
            guard let t = axAttribute($0, kAXTitleAttribute as String) as? String else { return false }
            return t == target
        }
        if let exact { return exact }

        let normExact = items.first {
            guard let t = axAttribute($0, kAXTitleAttribute as String) as? String else { return false }
            return normalize(t) == needle
        }
        if let normExact { return normExact }

        let prefix = items.first {
            guard let t = axAttribute($0, kAXTitleAttribute as String) as? String else { return false }
            return normalize(t).hasPrefix(needle)
        }
        if let prefix { return prefix }

        return items.first {
            guard let t = axAttribute($0, kAXTitleAttribute as String) as? String else { return false }
            return normalize(t).contains(needle)
        }
    }

    // MARK: - Formatting

    private func formatElementLine(_ el: UIElementDTO) -> String {
        if el.role == "OCRText" {
            let display = el.title ?? ""
            return "[\(el.ref)] OCR \"\(display.prefix(100))\" @\(Int(el.bounds.x)),\(Int(el.bounds.y)) \(Int(el.bounds.width))x\(Int(el.bounds.height))"
        }
        let shortRole = el.role.hasPrefix("AX") ? String(el.role.dropFirst(2)) : el.role
        var parts: [String] = ["[\(el.ref)]", shortRole]
        let display = el.title ?? el.label ?? el.placeholder
        if let d = display, !d.isEmpty {
            parts.append("\"\(d.prefix(80))\"")
        }
        if let v = el.value, !v.isEmpty, v != display {
            parts.append("val=\"\(v.prefix(60))\"")
        }
        var flags: [String] = []
        if !el.enabled { flags.append("disabled") }
        if el.focused { flags.append("focused") }
        if el.inWebArea { flags.append("web") }
        if !flags.isEmpty {
            parts.append("(\(flags.joined(separator: ",")))")
        }
        parts.append("@\(Int(el.bounds.x)),\(Int(el.bounds.y)) \(Int(el.bounds.width))x\(Int(el.bounds.height))")
        return parts.joined(separator: " ")
    }

    private func formatDiffSnapshotText(
        snapshotId: String,
        window: WindowInfoDTO,
        prevMap: [String: String],
        newMap: [String: String],
        truncated: Bool
    ) -> String {
        var added: [String] = []
        var changed: [String] = []
        var removed: [String] = []
        var unchanged = 0

        for (k, newLine) in newMap {
            if let oldLine = prevMap[k] {
                // Compare content ignoring ref number shifts
                let stripRef = { (s: String) -> String in
                    guard let spaceIdx = s.firstIndex(of: " ") else { return s }
                    return String(s[spaceIdx...])
                }
                if stripRef(oldLine) == stripRef(newLine) {
                    unchanged += 1
                } else {
                    changed.append("~ \(newLine)")
                }
            } else {
                added.append("+ \(newLine)")
            }
        }
        for (k, oldLine) in prevMap where newMap[k] == nil {
            removed.append("- \(oldLine)")
        }

        var lines: [String] = []
        lines.append("Snapshot \(snapshotId) (diff) | \(window.app) (wid=\(window.windowId), pid=\(window.pid)) \"\(window.title)\" [\(Int(window.bounds.x)),\(Int(window.bounds.y)) \(Int(window.bounds.width))x\(Int(window.bounds.height))]")
        if added.isEmpty && changed.isEmpty && removed.isEmpty {
            lines.append("No UI changes. Unchanged: \(unchanged) elements")
        } else {
            lines.append(contentsOf: added)
            lines.append(contentsOf: changed)
            lines.append(contentsOf: removed)
            lines.append("Unchanged: \(unchanged) elements")
        }
        if truncated {
            lines.append("... (truncated; pass query or larger max_elements to refine)")
        }
        return lines.joined(separator: "\n")
    }

    func formatSnapshotText(
        snapshotId: String,
        window: WindowInfoDTO,
        elements: [UIElementDTO],
        truncated: Bool,
        ocrUsed: Bool = false,
        ocrCount: Int = 0
    ) -> String {
        var lines: [String] = []
        lines.append("Snapshot \(snapshotId) | \(window.app) (wid=\(window.windowId), pid=\(window.pid)) \"\(window.title)\" [\(Int(window.bounds.x)),\(Int(window.bounds.y)) \(Int(window.bounds.width))x\(Int(window.bounds.height))]")
        var ocrHeaderPrinted = false
        for el in elements {
            if el.role == "OCRText" && !ocrHeaderPrinted {
                ocrHeaderPrinted = true
                lines.append("--- OCR fallback (\(ocrCount) text elements; clickable via ref o1..o\(ocrCount)) ---")
            }
            lines.append(formatElementLine(el))
        }
        if ocrUsed && !ocrHeaderPrinted {
            lines.append("--- OCR fallback (0 text elements found) ---")
        }
        if truncated {
            lines.append("... (truncated; pass query or larger max_elements to refine)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - AX Helpers

    private func axMultipleAttributes(_ el: AXUIElement, _ attrs: [String]) -> [String: CFTypeRef] {
        var values: CFArray?
        let cfAttrs = attrs as CFArray
        let err = AXUIElementCopyMultipleAttributeValues(el, cfAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard err == .success, let arr = values as? [Any] else {
            return [:]
        }
        var dict: [String: CFTypeRef] = [:]
        let count = min(attrs.count, arr.count)
        for i in 0..<count {
            let obj = arr[i] as CFTypeRef
            if CFGetTypeID(obj) == AXValueGetTypeID() {
                let axVal = obj as! AXValue
                if AXValueGetType(axVal) == .axError {
                    continue
                }
            }
            dict[attrs[i]] = obj
        }
        return dict
    }

    private func extractFrame(from attrs: [String: CFTypeRef]) -> CGRect? {
        guard let posVal = attrs[kAXPositionAttribute as String],
              let szVal = attrs[kAXSizeAttribute as String] else {
            return nil
        }
        guard CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(szVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        let ok1 = AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        let ok2 = AXValueGetValue(szVal as! AXValue, .cgSize, &sz)
        guard ok1 && ok2 else { return nil }
        if !pt.x.isFinite || !pt.y.isFinite || !sz.width.isFinite || !sz.height.isFinite {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    func isElementFocused(ref: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let rec = try? resolveRef(ref) else { return false }
        return (axAttribute(rec.axElement, kAXFocusedAttribute as String) as? Bool) ?? false
    }

    private func axAttribute(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private func readChildren(_ el: AXUIElement) -> [AXUIElement]? {
        return axAttribute(el, kAXChildrenAttribute as String) as? [AXUIElement]
    }

    private func readActions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] else {
            return []
        }
        return arr
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        guard let posVal = axAttribute(el, kAXPositionAttribute as String),
              let szVal = axAttribute(el, kAXSizeAttribute as String) else {
            return nil
        }
        guard CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(szVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        let ok1 = AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        let ok2 = AXValueGetValue(szVal as! AXValue, .cgSize, &sz)
        guard ok1 && ok2 else { return nil }
        if !pt.x.isFinite || !pt.y.isFinite || !sz.width.isFinite || !sz.height.isFinite {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private func readSafeValue(_ el: AXUIElement) -> String? {
        guard let raw = axAttribute(el, kAXValueAttribute as String) else { return nil }
        if let s = raw as? String {
            return cleanString(s)
        }
        if let n = raw as? NSNumber {
            return n.stringValue
        }
        return nil
    }

    private func cleanString(_ s: String?) -> String? {
        guard let s else { return nil }
        let collapsed = s.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    private func trimValue(_ s: String?) -> String? {
        guard let s else { return nil }
        if s.count <= 160 { return s }
        return String(s.prefix(160)) + "..."
    }
}
