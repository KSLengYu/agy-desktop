import AppKit
import ApplicationServices
import CoreGraphics

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var socketServer: SocketServer?
    private var permissionTimer: Timer?

    private var stateMenuItem: NSMenuItem?
    private var pauseToggleItem: NSMenuItem?
    private var agyModeItem: NSMenuItem?
    private var apiModeItem: NSMenuItem?
    private var protectTerminalsItem: NSMenuItem?
    private var pauseOnMouseItem: NSMenuItem?
    private var overlayToggleItem: NSMenuItem?
    private var axItem: NSMenuItem?
    private var screenItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let server = SocketServer(socketPath: AgyPaths.socketPath) { req in
            return Dispatcher.shared.handle(req)
        }

        do {
            let started = try server.start()
            if !started {
                NSLog("AgyDesktop daemon is already running on %@", AgyPaths.socketPath)
                NSApp.terminate(nil)
                return
            }
            self.socketServer = server
        } catch {
            NSLog("AgyDesktop failed to start socket server: %@", error.localizedDescription)
            NSApp.terminate(nil)
            return
        }

        OverlayManager.shared.setup()

        SafetyMonitor.shared.onPauseChanged = { [weak self] paused, reason in
            OverlayManager.shared.setPaused(paused, reason: reason)
            self?.updateStatusIconAndMenu()
        }
        SafetyMonitor.shared.ensureStarted()

        setupMenuBar()
        OCREngine.shared.warmUp()

        // Periodically check if Accessibility was newly granted so CGEventTap auto-starts
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            if AXIsProcessTrusted() && !SafetyMonitor.shared.isEventTapActive {
                SafetyMonitor.shared.ensureStarted()
            }
            self?.updateStatusIconAndMenu()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        SafetyMonitor.shared.stop()
        socketServer?.stop()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            if let img = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "AgyDesktop") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "AGY"
            }
            btn.toolTip = "AgyDesktop Computer Use Daemon"
        }

        let menu = NSMenu()
        menu.delegate = self

        let state = NSMenuItem(title: "Status: Idle", action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        self.stateMenuItem = state

        let pauseItem = NSMenuItem(title: "Pause AI Control (Esc / ⌃⌥Esc)", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)
        self.pauseToggleItem = pauseItem

        menu.addItem(NSMenuItem.separator())

        let agyItem = NSMenuItem(title: "Mode: AGY 自身模型 (MCP)", action: #selector(selectAGYMode), keyEquivalent: "")
        agyItem.target = self
        menu.addItem(agyItem)
        self.agyModeItem = agyItem

        let apiItem = NSMenuItem(title: "Mode: Gemini API (Autopilot)", action: #selector(selectAPIMode), keyEquivalent: "")
        apiItem.target = self
        menu.addItem(apiItem)
        self.apiModeItem = apiItem

        menu.addItem(NSMenuItem.separator())

        let protItem = NSMenuItem(title: "Protect Terminals & IDEs from Typing", action: #selector(toggleProtectTerminals), keyEquivalent: "")
        protItem.target = self
        menu.addItem(protItem)
        self.protectTerminalsItem = protItem

        let mousePauseItem = NSMenuItem(title: "Pause on Mouse Move", action: #selector(togglePauseOnMouse), keyEquivalent: "")
        mousePauseItem.target = self
        menu.addItem(mousePauseItem)
        self.pauseOnMouseItem = mousePauseItem

        menu.addItem(NSMenuItem.separator())

        let ax = NSMenuItem(title: "Accessibility: Checking...", action: #selector(handleAXClick), keyEquivalent: "")
        ax.target = self
        menu.addItem(ax)
        self.axItem = ax

        let scr = NSMenuItem(title: "Screen Recording: Checking...", action: #selector(handleScreenClick), keyEquivalent: "")
        scr.target = self
        menu.addItem(scr)
        self.screenItem = scr

        menu.addItem(NSMenuItem.separator())

        let overlayItem = NSMenuItem(title: "Show Virtual Cursor Overlay", action: #selector(toggleOverlay), keyEquivalent: "")
        overlayItem.target = self
        overlayItem.state = .on
        menu.addItem(overlayItem)
        self.overlayToggleItem = overlayItem

        let demo = NSMenuItem(title: "Show AI Cursor Demo", action: #selector(handleDemo), keyEquivalent: "")
        demo.target = self
        menu.addItem(demo)

        let quit = NSMenuItem(title: "Quit AgyDesktop", action: #selector(handleQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        self.statusItem = item
        self.statusMenu = menu
        updateStatusIconAndMenu()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateStatusIconAndMenu()
    }

    private func updateStatusIconAndMenu() {
        let paused = SafetyMonitor.shared.isPaused
        let active = SafetyMonitor.shared.isAIActive
        let axOK = AXIsProcessTrusted()
        let scrOK = ScreenCaptureEngine.shared.isScreenRecordingGranted()

        if paused {
            let reason = SafetyMonitor.shared.pauseReason ?? "Paused"
            stateMenuItem?.title = "Status: Paused (\(reason))"
            pauseToggleItem?.title = "Resume AI Control"
        } else if active {
            stateMenuItem?.title = "Status: Active (\(SafetyMonitor.shared.lastAction ?? "working"))"
            pauseToggleItem?.title = "Pause AI Control (⌃⌥Esc)"
        } else {
            stateMenuItem?.title = "Status: Idle"
            pauseToggleItem?.title = "Pause AI Control (⌃⌥Esc)"
        }

        axItem?.title = axOK ? "✓ Accessibility Granted" : "Grant Accessibility..."
        screenItem?.title = scrOK ? "✓ Screen Recording Granted" : "Grant Screen Recording..."
        overlayToggleItem?.state = OverlayManager.shared.isOverlayEnabled ? .on : .off
        let mode = AgyConfigStore.shared.executionMode
        agyModeItem?.state = (mode == "agy") ? .on : .off
        apiModeItem?.state = (mode == "api") ? .on : .off
        protectTerminalsItem?.state = AgyConfigStore.shared.protectTerminals ? .on : .off
        pauseOnMouseItem?.state = SafetyMonitor.shared.pauseOnMouseMove ? .on : .off

        if let btn = statusItem?.button {
            let symbolName = paused ? "pause.circle" : (active ? "cursorarrow.click.2" : "cursorarrow.rays")
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AgyDesktop") {
                img.isTemplate = true
                btn.image = img
            }
        }
    }

    @objc private func togglePause() {
        if SafetyMonitor.shared.isPaused {
            SafetyMonitor.shared.resume()
        } else {
            SafetyMonitor.shared.pause(reason: "Paused from menu bar")
        }
    }

    @objc private func selectAGYMode() {
        AgyConfigStore.shared.setExecutionMode("agy")
        OverlayManager.shared.setExecutionMode("agy")
        updateStatusIconAndMenu()
    }

    @objc private func selectAPIMode() {
        AgyConfigStore.shared.setExecutionMode("api")
        OverlayManager.shared.setExecutionMode("api")
        updateStatusIconAndMenu()
    }

    @objc private func toggleProtectTerminals() {
        let next = !AgyConfigStore.shared.protectTerminals
        AgyConfigStore.shared.setProtectTerminals(next)
        updateStatusIconAndMenu()
    }

    @objc private func togglePauseOnMouse() {
        let next = !SafetyMonitor.shared.pauseOnMouseMove
        SafetyMonitor.shared.pauseOnMouseMove = next
        updateStatusIconAndMenu()
    }

    @objc private func toggleOverlay() {
        let next = !OverlayManager.shared.isOverlayEnabled
        OverlayManager.shared.setOverlayEnabled(next)
        overlayToggleItem?.state = next ? .on : .off
    }

    @objc private func handleAXClick() {
        AppDelegate.openAccessibilitySettings(prompt: true)
    }

    @objc private func handleScreenClick() {
        AppDelegate.openScreenRecordingSettings(prompt: true)
    }

    @objc private func handleDemo() {
        OverlayManager.shared.runDemoAnimation()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    static func openAccessibilitySettings(prompt: Bool) {
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openScreenRecordingSettings(prompt: Bool) {
        if prompt {
            _ = CGRequestScreenCaptureAccess()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
