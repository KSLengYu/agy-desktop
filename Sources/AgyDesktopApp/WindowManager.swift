import AppKit
import ApplicationServices
import CoreGraphics

final class WindowManager {
    static let shared = WindowManager()
    private init() {}

    func listWindows(appFilter: String? = nil, includeMinimized: Bool = false, includePopups: Bool = false) -> [WindowInfoDTO] {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let options: CGWindowListOption = includeMinimized
            ? [.excludeDesktopElements]
            : [.optionOnScreenOnly, .excludeDesktopElements]

        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let needle = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var results: [WindowInfoDTO] = []
        var appCache: [Int32: NSRunningApplication] = [:]

        for entry in rawList {
            guard let windowId = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue else {
                continue
            }
            if pid == ownPid { continue }
            if !includePopups {
                if layer != 0 { continue }
            } else {
                if layer < 0 || layer >= 200 { continue }
            }

            let boundsDict = entry[kCGWindowBounds as String] as? [String: Any]
            let x = (boundsDict?["X"] as? NSNumber)?.doubleValue ?? 0
            let y = (boundsDict?["Y"] as? NSNumber)?.doubleValue ?? 0
            let w = (boundsDict?["Width"] as? NSNumber)?.doubleValue ?? 0
            let h = (boundsDict?["Height"] as? NSNumber)?.doubleValue ?? 0
            if layer == 0 {
                if w < 10 || h < 10 { continue }
            } else {
                if w < 20 || h < 20 { continue }
            }

            let runningApp: NSRunningApplication?
            if let cached = appCache[pid] {
                runningApp = cached
            } else {
                runningApp = NSRunningApplication(processIdentifier: pid)
                if let r = runningApp { appCache[pid] = r }
            }

            if layer != 0 && runningApp?.activationPolicy != .regular {
                continue
            }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String)
                ?? runningApp?.localizedName
                ?? "PID \(pid)"
            let bundleId = runningApp?.bundleIdentifier
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false

            if !includeMinimized && !isOnScreen { continue }
            if includeMinimized && !isOnScreen && title.isEmpty { continue }

            if let needle, !needle.isEmpty {
                let matchOwner = ownerName.lowercased().contains(needle)
                let matchBundle = bundleId?.lowercased().contains(needle) ?? false
                let matchTitle = title.lowercased().contains(needle)
                if !matchOwner && !matchBundle && !matchTitle { continue }
            }

            results.append(WindowInfoDTO(
                windowId: windowId,
                pid: pid,
                app: ownerName,
                bundleId: bundleId,
                title: title,
                bounds: RectDTO(x: x, y: y, width: w, height: h),
                layer: layer,
                isOnScreen: isOnScreen,
                isFrontmost: pid == frontPid,
                isMinimized: !isOnScreen,
                isPopup: layer != 0
            ))
        }

        return results
    }

    func findWindow(windowId: UInt32? = nil, pid: Int32? = nil, app: String? = nil) -> WindowInfoDTO? {
        let windows = listWindows(appFilter: nil, includeMinimized: false)
        if let wid = windowId {
            return windows.first { $0.windowId == wid }
        }
        if let p = pid {
            return windows.first { $0.pid == p }
        }
        if let app, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let needle = app.lowercased()
            if let exact = windows.first(where: { $0.app.lowercased() == needle || $0.bundleId?.lowercased() == needle }) {
                return exact
            }
            return windows.first {
                $0.app.lowercased().contains(needle) ||
                ($0.bundleId?.lowercased().contains(needle) ?? false) ||
                $0.title.lowercased().contains(needle)
            }
        }
        return windows.first(where: { $0.isFrontmost }) ?? windows.first
    }

    func openApp(_ target: String, activate: Bool = true) throws -> [String: AnyCodable] {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DesktopError("invalid_params", "app name or bundle_id is required")
        }

        let needle = trimmed.lowercased()
        let running = NSWorkspace.shared.runningApplications.first { app in
            (app.bundleIdentifier?.lowercased() == needle) ||
            (app.localizedName?.lowercased() == needle)
        }

        if let app = running {
            if activate {
                app.unhide()
                app.activate()
            }
            return [
                "app": AnyCodable(app.localizedName ?? trimmed),
                "bundle_id": AnyCodable(app.bundleIdentifier ?? ""),
                "pid": AnyCodable(Int(app.processIdentifier)),
                "already_running": AnyCodable(true)
            ]
        }

        var appURL: URL?
        if trimmed.contains("/") {
            let candidate = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath()
            let allowedRoots = [
                "/Applications",
                "/System/Applications",
                "/System/Library/CoreServices",
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
            ].map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
            let pathStr = candidate.path
            let isInAllowedDir = allowedRoots.contains { root in pathStr.hasPrefix(root + "/") }
            guard candidate.pathExtension.lowercased() == "app" && isInAllowedDir else {
                throw DesktopError("invalid_app_path", "App path must be a .app bundle inside /Applications, /System/Applications, /System/Library/CoreServices, or ~/Applications")
            }
            if FileManager.default.fileExists(atPath: pathStr) {
                appURL = candidate
            }
        }
        if appURL == nil, let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            appURL = byBundle
        }
        if appURL == nil {
            let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
            for dir in searchDirs {
                let candidate = URL(fileURLWithPath: dir).appendingPathComponent(trimmed.hasSuffix(".app") ? trimmed : "\(trimmed).app")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    appURL = candidate
                    break
                }
            }
        }

        if let url = appURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = activate
            let sem = DispatchSemaphore(value: 0)
            let box = LockedBox<(NSRunningApplication?, Error?)?>(nil)
            NSWorkspace.shared.openApplication(at: url, configuration: config) { app, err in
                box.set((app, err))
                sem.signal()
            }
            let waited = sem.wait(timeout: .now() + 8.0)
            if waited == .timedOut {
                throw DesktopError("open_app_timeout", "Timed out launching \(url.lastPathComponent)")
            }
            if let outcome = box.get() {
                if let launchError = outcome.1 {
                    throw DesktopError("open_app_failed", launchError.localizedDescription)
                }
                if let launchedApp = outcome.0 {
                    return [
                        "app": AnyCodable(launchedApp.localizedName ?? trimmed),
                        "bundle_id": AnyCodable(launchedApp.bundleIdentifier ?? ""),
                        "pid": AnyCodable(Int(launchedApp.processIdentifier)),
                        "already_running": AnyCodable(false)
                    ]
                }
            }
        }

        // Fallback: /usr/bin/open -a
        guard !trimmed.hasPrefix("-") else {
            throw DesktopError("invalid_params", "Invalid app name '\(trimmed)'")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = activate ? ["-a", trimmed] : ["-g", "-a", trimmed]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "open -a failed"
            throw DesktopError("open_app_failed", msg)
        }
        Thread.sleep(forTimeInterval: 0.35)
        let afterApp = NSWorkspace.shared.runningApplications.first { app in
            (app.bundleIdentifier?.lowercased() == needle) ||
            (app.localizedName?.lowercased() == needle) ||
            (app.localizedName?.lowercased().contains(needle) ?? false)
        }
        return [
            "app": AnyCodable(afterApp?.localizedName ?? trimmed),
            "bundle_id": AnyCodable(afterApp?.bundleIdentifier ?? ""),
            "pid": AnyCodable(Int(afterApp?.processIdentifier ?? 0)),
            "already_running": AnyCodable(false)
        ]
    }

    func focusWindow(windowId: UInt32? = nil, pid: Int32? = nil, app: String? = nil) throws -> WindowInfoDTO {
        guard let target = findWindow(windowId: windowId, pid: pid, app: app) else {
            throw DesktopError("window_not_found", "No matching on-screen window found")
        }

        if let running = NSRunningApplication(processIdentifier: target.pid) {
            running.unhide()
            running.activate()
        }

        if AXIsProcessTrusted() {
            if let axWin = AccessibilityEngine.shared.resolveAXWindow(for: target) {
                let mainErr = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                if mainErr != .success {
                    NSLog("WindowManager.focusWindow: kAXMainAttribute failed (%d) on %@ (%u)", mainErr.rawValue, target.app, target.windowId)
                }
                let raiseErr = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                if raiseErr != .success {
                    NSLog("WindowManager.focusWindow: kAXRaiseAction failed (%d) on %@ (%u)", raiseErr.rawValue, target.app, target.windowId)
                }
            }
        }

        OverlayManager.shared.setWindowGlow(target.bounds.cgRect)
        return target
    }

    func moveResizeWindow(
        windowId: UInt32? = nil,
        pid: Int32? = nil,
        app: String? = nil,
        x: Double?,
        y: Double?,
        width: Double?,
        height: Double?
    ) throws -> WindowInfoDTO {
        guard AXIsProcessTrusted() else {
            throw DesktopError("accessibility_permission_required", "Accessibility permission is required to move or resize windows. Open AgyDesktop menu bar icon -> Grant Accessibility.")
        }
        guard let target = findWindow(windowId: windowId, pid: pid, app: app) else {
            throw DesktopError("window_not_found", "No matching on-screen window found")
        }
        guard let axWin = AccessibilityEngine.shared.resolveAXWindow(for: target) else {
            throw DesktopError("ax_window_not_found", "Could not resolve AXWindow for \(target.app) (\(target.windowId))")
        }

        var axErrors: [String] = []
        var attempted = 0
        if x != nil || y != nil {
            attempted += 1
            var pos = CGPoint(x: x ?? target.bounds.x, y: y ?? target.bounds.y)
            if let axVal = AXValueCreate(.cgPoint, &pos) {
                let err = AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, axVal)
                if err != .success {
                    axErrors.append("position AXError \(err.rawValue)")
                }
            }
        }
        if width != nil || height != nil {
            attempted += 1
            var sz = CGSize(width: max(80, width ?? target.bounds.width), height: max(60, height ?? target.bounds.height))
            if let axVal = AXValueCreate(.cgSize, &sz) {
                let err = AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, axVal)
                if err != .success {
                    axErrors.append("size AXError \(err.rawValue)")
                }
            }
        }
        if attempted > 0 && axErrors.count == attempted {
            throw DesktopError("ax_move_resize_failed", "Failed to move/resize \(target.app) (\(target.windowId)): \(axErrors.joined(separator: ", "))")
        }
        if !axErrors.isEmpty {
            NSLog("WindowManager.moveResizeWindow partial failure on %@ (%u): %@", target.app, target.windowId, axErrors.joined(separator: ", "))
        }

        Thread.sleep(forTimeInterval: 0.08)
        let updated = findWindow(windowId: target.windowId) ?? target
        OverlayManager.shared.setWindowGlow(updated.bounds.cgRect)
        return updated
    }
}
