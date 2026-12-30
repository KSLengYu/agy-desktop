import Foundation
import ApplicationServices
import CoreGraphics

final class SafetyMonitor {
    static let shared = SafetyMonitor()

    private let lock = NSLock()
    private var _isPaused = false
    private var _pauseReason: String?
    private var _isAIActive = false
    private var _lastAction: String?
    private var _lastWarpTime: CFAbsoluteTime = 0
    private var _lastHumanMousePos: CGPoint?
    private var _cumulativeMoveDistance: CGFloat = 0
    private var _tapActive = false
    private var _activeCount = 0
    private var _pauseOnMouseMove = true
    private var _lastEscTime: CFAbsoluteTime = 0

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var _isStarting = false
    private var _tapGeneration: UInt64 = 0

    var onPauseChanged: ((Bool, String?) -> Void)?

    private init() {
        _pauseOnMouseMove = AgyConfigStore.shared.pauseOnMouseMove
    }

    var pauseOnMouseMove: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _pauseOnMouseMove
        }
        set {
            lock.lock()
            _pauseOnMouseMove = newValue
            lock.unlock()
            AgyConfigStore.shared.setPauseOnMouseMove(newValue)
        }
    }

    var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPaused
    }

    var pauseReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return _pauseReason
    }

    var isAIActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isAIActive
    }

    var lastAction: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastAction
    }

    var isEventTapActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _tapActive
    }

    func setLastAction(_ description: String) {
        lock.lock()
        _lastAction = description
        lock.unlock()
    }

    func recordWarp() {
        lock.lock()
        _lastWarpTime = CFAbsoluteTimeGetCurrent()
        _lastHumanMousePos = nil
        _cumulativeMoveDistance = 0
        lock.unlock()
    }

    func beginActivity(_ description: String? = nil) {
        lock.lock()
        _activeCount += 1
        _isAIActive = true
        _cumulativeMoveDistance = 0
        _lastHumanMousePos = nil
        if let description {
            _lastAction = description
        }
        lock.unlock()
    }

    func endActivity() {
        lock.lock()
        _activeCount = max(0, _activeCount - 1)
        if _activeCount == 0 {
            _isAIActive = false
            _cumulativeMoveDistance = 0
            _lastHumanMousePos = nil
        }
        lock.unlock()
    }

    func pause(reason: String) {
        var changed = false
        var cb: ((Bool, String?) -> Void)?
        lock.lock()
        if !_isPaused || _pauseReason != reason {
            _isPaused = true
            _pauseReason = reason
            _lastAction = "Paused: \(reason)"
            changed = true
            cb = onPauseChanged
        }
        lock.unlock()

        if changed {
            DispatchQueue.main.async {
                cb?(true, reason)
            }
        }
    }

    func resume() {
        var changed = false
        var cb: ((Bool, String?) -> Void)?
        lock.lock()
        if _isPaused {
            _isPaused = false
            _pauseReason = nil
            _cumulativeMoveDistance = 0
            _lastHumanMousePos = nil
            _lastAction = "Resumed"
            changed = true
            cb = onPauseChanged
        }
        lock.unlock()

        if changed {
            DispatchQueue.main.async {
                cb?(false, nil)
            }
        }
    }

    func ensureStarted() {
        guard AXIsProcessTrusted() else {
            return
        }
        lock.lock()
        let alreadyRunning = (eventTap != nil && _tapActive) || _isStarting
        if alreadyRunning {
            lock.unlock()
            return
        }
        _isStarting = true
        _tapGeneration &+= 1
        let generation = _tapGeneration
        lock.unlock()

        let thread = Thread { [weak self] in
            guard let self else { return }
            self.setupEventTapOnCurrentThread(generation: generation)
        }
        thread.name = "dev.agy.desktop.eventtap"
        thread.qualityOfService = .userInteractive
        lock.lock()
        if _tapGeneration == generation {
            self.tapThread = thread
            lock.unlock()
            thread.start()
        } else {
            lock.unlock()
        }
    }

    func stop() {
        lock.lock()
        _tapGeneration &+= 1
        _isStarting = false
        let tap = eventTap
        let rl = tapRunLoop
        let source = runLoopSource
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        _tapActive = false
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl {
            if let source {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CFRunLoopStop(rl)
        }
    }

    private func setupEventTapOnCurrentThread(generation: UInt64) {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<SafetyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handleEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            lock.lock()
            if _tapGeneration == generation {
                _tapActive = false
                _isStarting = false
                tapThread = nil
            }
            lock.unlock()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let rl = CFRunLoopGetCurrent()

        lock.lock()
        guard _tapGeneration == generation else {
            lock.unlock()
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            return
        }
        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        tapRunLoop = rl
        _tapActive = true
        _isStarting = false
        lock.unlock()

        while true {
            lock.lock()
            let stillValid = (_tapGeneration == generation)
            lock.unlock()
            if !stillValid { break }
            CFRunLoopRunInMode(.defaultMode, 0.25, false)
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore our own synthetic events
        if event.getIntegerValueField(.eventSourceUserData) == AGY_EVENT_MAGIC {
            return
        }

        // Emergency stop hotkeys: ⌃⌥Esc always; single Esc while AI active; double-tap Esc anytime
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if keyCode == 53 {
                if flags.contains(.maskControl) && flags.contains(.maskAlternate) {
                    pause(reason: "Emergency stop ⌃⌥Esc")
                    return
                }
                let hasMods = flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) || flags.contains(.maskShift)
                if !hasMods {
                    let nowEsc = CFAbsoluteTimeGetCurrent()
                    lock.lock()
                    let active = _isAIActive
                    let paused = _isPaused
                    let sinceLastEsc = nowEsc - _lastEscTime
                    _lastEscTime = nowEsc
                    lock.unlock()

                    if !paused && active {
                        pause(reason: "Emergency stop Esc")
                        return
                    }
                    if !paused && sinceLastEsc > 0.04 && sinceLastEsc < 0.45 {
                        pause(reason: "Emergency stop double-Esc")
                        return
                    }
                }
            }
            return
        }

        // Physical mouse takeover only while AI is actively performing an operation
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let active = _isAIActive
        let paused = _isPaused
        let sinceWarp = now - _lastWarpTime
        let mouseTakeoverEnabled = _pauseOnMouseMove
        lock.unlock()

        guard active && !paused else { return }

        // Exempt clicks/moves on the HUD pill itself so Pause/Resume works cleanly
        if let hudFrame = OverlayManager.shared.hudPanelFrameQuartz(), hudFrame.insetBy(dx: -4, dy: -4).contains(event.location) {
            return
        }

        if type == .leftMouseDown || type == .rightMouseDown {
            pause(reason: "User mouse takeover")
            return
        }

        if type == .mouseMoved && mouseTakeoverEnabled {
            if sinceWarp < 0.15 {
                return
            }
            let loc = event.location
            var shouldPause = false
            lock.lock()
            if let prev = _lastHumanMousePos {
                let dx = loc.x - prev.x
                let dy = loc.y - prev.y
                let dist = hypot(dx, dy)
                if dist < 600 { // discard teleport outliers
                    _cumulativeMoveDistance += dist
                }
                if _cumulativeMoveDistance > 80 {
                    shouldPause = true
                }
            }
            _lastHumanMousePos = loc
            lock.unlock()

            if shouldPause {
                pause(reason: "User mouse takeover")
            }
        }
    }
}
