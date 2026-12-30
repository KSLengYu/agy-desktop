import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Overlay Ripple & Cursor State

private enum RippleKind {
    case leftClick
    case rightClick
    case backgroundAX
    case scroll
}

private struct RippleEffect {
    let centerQuartz: CGPoint
    let elementRectQuartz: CGRect?
    let kind: RippleKind
    let startTime: CFAbsoluteTime
    let duration: CFTimeInterval = 0.48
}

private struct HoldPulseEffect {
    let centerQuartz: CGPoint
    let startTime: CFAbsoluteTime
    let duration: CFTimeInterval
}

private struct TrailPoint {
    let pointQuartz: CGPoint
    let time: CFAbsoluteTime
}

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HUDPillView: NSView {
    static let shadowPad: CGFloat = 14

    var fillColor: NSColor = NSColor(calibratedRed: 0.055, green: 0.082, blue: 0.133, alpha: 0.95) {
        didSet { needsDisplay = true }
    }
    var borderColor: NSColor = NSColor(calibratedRed: 0.220, green: 0.741, blue: 0.973, alpha: 0.95) {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let pillRect = bounds.insetBy(dx: Self.shadowPad, dy: Self.shadowPad)
        let strokeRect = pillRect.insetBy(dx: 0.75, dy: 0.75)
        guard strokeRect.width > 0, strokeRect.height > 0 else { return }
        let path = NSBezierPath(roundedRect: strokeRect, xRadius: strokeRect.height / 2.0, yRadius: strokeRect.height / 2.0)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -3),
            blur: 9,
            color: NSColor.black.withAlphaComponent(0.32).cgColor
        )
        fillColor.setFill()
        path.fill()
        ctx.restoreGState()

        borderColor.setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }
}

private final class OverlayCanvasView: NSView {
    var cursorQuartz: CGPoint?
    var cursorLabel: String = "AGY"
    var cursorAlpha: CGFloat = 0
    var cursorScale: CGFloat = 1.0
    var trailPoints: [TrailPoint] = []
    var windowGlowRectQuartz: CGRect?
    var windowGlowAlpha: CGFloat = 0
    var ripples: [RippleEffect] = []
    var holdPulses: [HoldPulseEffect] = []

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let window = self.window else { return }
        ctx.clear(bounds)

        let windowOrigin = window.frame.origin

        func toLocalPoint(_ quartzPt: CGPoint) -> NSPoint {
            let appKitPt = quartzToAppKitPoint(quartzPt)
            return NSPoint(x: appKitPt.x - windowOrigin.x, y: appKitPt.y - windowOrigin.y)
        }

        func toLocalRect(_ quartzRect: CGRect) -> NSRect {
            let appKitRect = quartzToAppKitRect(quartzRect)
            return NSRect(
                x: appKitRect.origin.x - windowOrigin.x,
                y: appKitRect.origin.y - windowOrigin.y,
                width: appKitRect.size.width,
                height: appKitRect.size.height
            )
        }

        // 1. Active target window glow border
        if let glowRectQ = windowGlowRectQuartz, windowGlowAlpha > 0.01 {
            let local = toLocalRect(glowRectQ).insetBy(dx: 1.5, dy: 1.5)
            let path = NSBezierPath(roundedRect: local, xRadius: 10, yRadius: 10)
            ctx.saveGState()
            let glowColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.85 * windowGlowAlpha)
            ctx.setShadow(offset: .zero, blur: 12, color: glowColor.cgColor)
            glowColor.setStroke()
            path.lineWidth = 3.0
            path.stroke()
            ctx.restoreGState()

            let innerGlow = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.25 * windowGlowAlpha)
            innerGlow.setStroke()
            let outer = NSBezierPath(roundedRect: local.insetBy(dx: -2, dy: -2), xRadius: 12, yRadius: 12)
            outer.lineWidth = 1.5
            outer.stroke()
        }

        // 2. Ripples & targeted element highlight boxes
        let now = CFAbsoluteTimeGetCurrent()
        for ripple in ripples {
            let elapsed = now - ripple.startTime
            if elapsed < 0 || elapsed > ripple.duration { continue }
            let t = CGFloat(elapsed / ripple.duration)
            let ease = 1 - pow(1 - t, 3)
            let fade = 1 - t

            let baseColor: NSColor
            switch ripple.kind {
            case .leftClick:
                baseColor = NSColor(calibratedRed: 0.055, green: 0.647, blue: 0.914, alpha: 1) // #0EA5E9
            case .rightClick:
                baseColor = NSColor(calibratedRed: 0.659, green: 0.333, blue: 0.969, alpha: 1) // #A855F7
            case .backgroundAX:
                baseColor = NSColor(calibratedRed: 0.063, green: 0.725, blue: 0.506, alpha: 1) // #10B981
            case .scroll:
                baseColor = NSColor(calibratedRed: 0.220, green: 0.741, blue: 0.973, alpha: 1) // #38BDF8
            }

            if let elRectQ = ripple.elementRectQuartz {
                let localEl = toLocalRect(elRectQ)
                if localEl.width > 1 && localEl.height > 1 {
                    let elPath = NSBezierPath(roundedRect: localEl.insetBy(dx: -2, dy: -2), xRadius: 6, yRadius: 6)
                    baseColor.withAlphaComponent(0.14 * fade).setFill()
                    elPath.fill()
                    baseColor.withAlphaComponent(0.85 * fade).setStroke()
                    elPath.lineWidth = 2.0
                    elPath.stroke()
                }
            }

            let center = toLocalPoint(ripple.centerQuartz)
            let r1 = 6 + 34 * ease
            let circle1 = NSBezierPath(ovalIn: NSRect(x: center.x - r1, y: center.y - r1, width: r1 * 2, height: r1 * 2))
            baseColor.withAlphaComponent(0.85 * fade).setStroke()
            circle1.lineWidth = 2.5
            circle1.stroke()

            let r2 = 3 + 18 * ease
            let circle2 = NSBezierPath(ovalIn: NSRect(x: center.x - r2, y: center.y - r2, width: r2 * 2, height: r2 * 2))
            baseColor.withAlphaComponent(0.28 * fade).setFill()
            circle2.fill()
        }

        // 2b. Stationary hold pulse rings
        for pulse in holdPulses {
            let elapsed = now - pulse.startTime
            if elapsed < 0 || elapsed > pulse.duration { continue }
            let center = toLocalPoint(pulse.centerQuartz)
            let cycle = CGFloat((elapsed.truncatingRemainder(dividingBy: 0.45)) / 0.45)
            let r = 8 + 20 * cycle
            let ring = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.75 * (1 - cycle)).setStroke()
            ring.lineWidth = 2.4
            ring.stroke()

            let progress = CGFloat(min(1.0, elapsed / max(0.05, pulse.duration)))
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: 18, startAngle: 90, endAngle: 90 - 360 * progress, clockwise: true)
            NSColor(calibratedRed: 0.055, green: 0.647, blue: 0.914, alpha: 0.92).setStroke()
            arc.lineWidth = 3.0
            arc.lineCapStyle = .round
            arc.stroke()
        }

        // 2c. Soft fading cursor motion trail
        if trailPoints.count >= 2 && cursorAlpha > 0.02 {
            let count = trailPoints.count
            for i in 1..<count {
                let p0 = trailPoints[i - 1]
                let p1 = trailPoints[i]
                let age = now - p1.time
                if age > 0.22 { continue }
                let life = CGFloat(max(0, 1.0 - age / 0.22))
                let t = CGFloat(i) / CGFloat(count - 1)
                let seg = NSBezierPath()
                seg.move(to: toLocalPoint(p0.pointQuartz))
                seg.line(to: toLocalPoint(p1.pointQuartz))
                seg.lineCapStyle = .round
                seg.lineWidth = 1.5 + 4.0 * t
                NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.42 * t * life * cursorAlpha).setStroke()
                seg.stroke()
            }
        }

        // 3. AI Vector Cursor + Pill Tag
        if let cursorQ = cursorQuartz, cursorAlpha > 0.01 {
            let tip = toLocalPoint(cursorQ)
            drawCursor(at: tip, label: cursorLabel, alpha: cursorAlpha, scale: cursorScale, ctx: ctx)
        }
    }

    private func drawCursor(at tip: NSPoint, label: String, alpha: CGFloat, scale: CGFloat, ctx: CGContext) {
        // Sleek angled vector pointer with hotspot anchored at `tip` (with tactile press dip scale)
        ctx.saveGState()
        ctx.translateBy(x: tip.x, y: tip.y)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -tip.x, y: -tip.y)

        let pointer = NSBezierPath()
        pointer.move(to: tip)
        pointer.line(to: NSPoint(x: tip.x, y: tip.y - 21))
        pointer.line(to: NSPoint(x: tip.x + 5.5, y: tip.y - 16.5))
        pointer.line(to: NSPoint(x: tip.x + 9.8, y: tip.y - 24.5))
        pointer.line(to: NSPoint(x: tip.x + 13.0, y: tip.y - 22.8))
        pointer.line(to: NSPoint(x: tip.x + 8.8, y: tip.y - 14.9))
        pointer.line(to: NSPoint(x: tip.x + 15.8, y: tip.y - 14.5))
        pointer.close()

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2),
            blur: 5,
            color: NSColor.black.withAlphaComponent(0.45 * alpha).cgColor
        )
        NSColor(calibratedRed: 0.055, green: 0.647, blue: 0.914, alpha: alpha).setFill() // #0EA5E9
        pointer.fill()
        ctx.restoreGState()

        NSColor.white.withAlphaComponent(0.95 * alpha).setStroke()
        pointer.lineWidth = 1.6
        pointer.lineJoinStyle = .round
        pointer.stroke()
        ctx.restoreGState()

        // Frosted dark pill tag beside pointer
        let displayLabel = label.isEmpty ? "AGY" : label
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95 * alpha)
        ]
        let textSize = (displayLabel as NSString).size(withAttributes: attrs)
        let pillWidth = min(220, textSize.width + 14)
        let pillHeight: CGFloat = 20
        let pillRect = NSRect(
            x: tip.x + 16,
            y: tip.y - 26,
            width: pillWidth,
            height: pillHeight
        )
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillHeight / 2, yRadius: pillHeight / 2)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1),
            blur: 4,
            color: NSColor.black.withAlphaComponent(0.35 * alpha).cgColor
        )
        NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.16, alpha: 0.88 * alpha).setFill()
        pillPath.fill()
        ctx.restoreGState()

        NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.65 * alpha).setStroke()
        pillPath.lineWidth = 1.0
        pillPath.stroke()

        let textRect = NSRect(
            x: pillRect.minX + 7,
            y: pillRect.minY + (pillHeight - textSize.height) / 2 - 0.5,
            width: pillWidth - 14,
            height: textSize.height
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        var drawAttrs = attrs
        drawAttrs[.paragraphStyle] = paragraph
        (displayLabel as NSString).draw(in: textRect, withAttributes: drawAttrs)
    }
}

final class OverlayManager {
    static let shared = OverlayManager()

    private var overlayWindows: [NSWindow] = []
    private var canvasViews: [OverlayCanvasView] = []
    private var hudPanel: NonActivatingPanel?
    private var hudPillView: HUDPillView?
    private var hudDot: NSView?
    private var hudBadgeBg: NSView?
    private var hudBadge: NSTextField?
    private var hudLabel: NSTextField?
    private var hudButton: NSButton?
    private let hudFrameLock = NSLock()
    private var cachedHUDFrameQuartz: CGRect?
    private var cachedHUDVisible = false
    private var executionMode: String = "agy"

    private var animationTimer: Timer?
    private var fadeWorkItem: DispatchWorkItem?

    // Cursor animation state (Quartz coordinates)
    private var currentCursor: CGPoint?
    private var animStartCursor: CGPoint?
    private var animTargetCursor: CGPoint?
    private var animStartTime: CFAbsoluteTime = 0
    private var animDuration: CFTimeInterval = 0.20

    private var cursorAlpha: CGFloat = 0
    private var targetCursorAlpha: CGFloat = 0
    private var cursorLabel: String = "AGY"
    private var cursorScale: CGFloat = 1.0
    private var clickPressStartTime: CFAbsoluteTime?
    private var trailPoints: [TrailPoint] = []

    private var windowGlowRect: CGRect?
    private var targetWindowGlowRect: CGRect?
    private var windowGlowAlpha: CGFloat = 0
    private var targetWindowGlowAlpha: CGFloat = 0

    private var ripples: [RippleEffect] = []
    private var holdPulses: [HoldPulseEffect] = []
    private var isPaused = false
    private var pauseReason: String?
    private var hudStatusText = "AGY · Idle"
    private var isHUDVisible = false
    private var isDemoRunning = false
    private(set) var isOverlayEnabled = true

    private var screenObserver: NSObjectProtocol?

    private init() {}

    func setup() {
        executionMode = AgyConfigStore.shared.executionMode
        DispatchQueue.main.async {
            self.rebuildOverlayWindows()
            self.setupHUDPanel()
            if self.screenObserver == nil {
                self.screenObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.rebuildOverlayWindows()
                    self?.repositionHUDPanel()
                }
            }
        }
    }

    func hudPanelFrameQuartz() -> CGRect? {
        hudFrameLock.lock()
        defer { hudFrameLock.unlock() }
        guard cachedHUDVisible else { return nil }
        return cachedHUDFrameQuartz
    }

    func setExecutionMode(_ mode: String) {
        let normalized = (mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "api") ? "api" : "agy"
        DispatchQueue.main.async {
            self.executionMode = normalized
            self.refreshHUDContent()
        }
    }

    func ownWindowNumbers() -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        let fetch = {
            for w in self.overlayWindows where w.windowNumber > 0 {
                ids.insert(CGWindowID(w.windowNumber))
            }
            if let hud = self.hudPanel, hud.windowNumber > 0 {
                ids.insert(CGWindowID(hud.windowNumber))
            }
        }
        if Thread.isMainThread {
            fetch()
        } else {
            DispatchQueue.main.sync { fetch() }
        }
        return ids
    }

    private func rebuildOverlayWindows() {
        for w in overlayWindows {
            w.orderOut(nil)
            w.close()
        }
        overlayWindows.removeAll()
        canvasViews.removeAll()

        let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.ignoresMouseEvents = true
            win.hasShadow = false
            win.level = level
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.isReleasedWhenClosed = false

            let canvas = OverlayCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
            canvas.wantsLayer = true
            win.contentView = canvas
            win.orderFrontRegardless()

            overlayWindows.append(win)
            canvasViews.append(canvas)
        }
        pushStateToCanvases()
    }

    private func setupHUDPanel() {
        hudPanel?.orderOut(nil)
        hudPanel?.close()

        let pad = HUDPillView.shadowPad
        let width: CGFloat = 420
        let height: CGFloat = 44
        let panelWidth = width + pad * 2
        let panelHeight = height + pad * 2
        let panel = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.alphaValue = 0

        let pill = HUDPillView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))

        let dot = NSView(frame: NSRect(x: pad + 14, y: pad + (height - 10) / 2, width: 10, height: 10))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = NSColor(calibratedRed: 0.220, green: 0.741, blue: 0.973, alpha: 1).cgColor
        pill.addSubview(dot)

        let badgeBg = NSView(frame: NSRect(x: pad + 31, y: pad + (height - 22) / 2, width: 42, height: 22))
        badgeBg.wantsLayer = true
        badgeBg.layer?.cornerRadius = 11
        badgeBg.layer?.masksToBounds = true
        badgeBg.layer?.backgroundColor = NSColor(calibratedRed: 0.008, green: 0.518, blue: 0.780, alpha: 1).cgColor
        pill.addSubview(badgeBg)

        let badge = NSTextField(labelWithString: "AGY")
        badge.isBordered = false
        badge.drawsBackground = false
        badge.backgroundColor = .clear
        badge.alignment = .center
        badge.font = NSFont.systemFont(ofSize: 10.5, weight: .bold)
        badge.textColor = .white
        let badgeH = ceil(badge.fittingSize.height)
        badge.frame = NSRect(x: 0, y: round((22 - badgeH) / 2), width: 42, height: badgeH)
        badgeBg.addSubview(badge)

        let label = NSTextField(labelWithString: "Idle")
        label.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        label.textColor = NSColor(calibratedRed: 0.973, green: 0.980, blue: 0.988, alpha: 1) // #F8FAFC
        label.lineBreakMode = .byTruncatingTail
        let labelH = ceil(label.fittingSize.height)
        label.frame = NSRect(x: pad + 82, y: pad + round((height - labelH) / 2), width: width - 82 - 102 - 20, height: labelH)
        pill.addSubview(label)

        let button = NSButton(title: "", target: self, action: #selector(hudButtonClicked))
        button.bezelStyle = .inline
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 13
        button.layer?.masksToBounds = true
        button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        button.frame = NSRect(x: pad + width - 108, y: pad + (height - 26) / 2, width: 96, height: 26)
        pill.addSubview(button)

        panel.contentView = pill
        panel.orderFrontRegardless()

        self.hudPanel = panel
        self.hudPillView = pill
        self.hudDot = dot
        self.hudBadgeBg = badgeBg
        self.hudBadge = badge
        self.hudLabel = label
        self.hudButton = button
        repositionHUDPanel()
        refreshHUDContent()
    }

    private func screenContaining(quartzRect: CGRect?) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        if let rect = quartzRect {
            let centerAK = quartzToAppKitPoint(CGPoint(x: rect.midX, y: rect.midY))
            if let hit = screens.first(where: { $0.frame.contains(centerAK) }) {
                return hit
            }
        }
        if let cur = currentCursor {
            let curAK = quartzToAppKitPoint(cur)
            if let hit = screens.first(where: { $0.frame.contains(curAK) }) {
                return hit
            }
        }
        let primaryBounds = CGDisplayBounds(CGMainDisplayID())
        let primaryAK = quartzToAppKitPoint(CGPoint(x: primaryBounds.midX, y: primaryBounds.midY))
        return screens.first(where: { $0.frame.contains(primaryAK) }) ?? screens.first
    }

    private func repositionHUDPanel(for targetQuartzRect: CGRect? = nil) {
        guard let panel = hudPanel else { return }
        guard let screen = screenContaining(quartzRect: targetQuartzRect ?? targetWindowGlowRect ?? windowGlowRect) else { return }
        let pad = HUDPillView.shadowPad
        let visible = screen.visibleFrame
        let pillHeight = panel.frame.height - pad * 2
        let x = visible.midX - panel.frame.width / 2
        let y = visible.maxY - pillHeight - 14 - pad
        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
        let visiblePillFrame = panel.frame.insetBy(dx: pad, dy: pad)
        let quartzRect = NSRect(
            x: visiblePillFrame.origin.x,
            y: primaryDisplayHeight() - visiblePillFrame.origin.y - visiblePillFrame.height,
            width: visiblePillFrame.width,
            height: visiblePillFrame.height
        )
        hudFrameLock.lock()
        cachedHUDFrameQuartz = quartzRect
        hudFrameLock.unlock()
    }

    @objc private func hudButtonClicked() {
        if SafetyMonitor.shared.isPaused {
            SafetyMonitor.shared.resume()
        } else {
            SafetyMonitor.shared.pause(reason: "Paused from HUD")
        }
    }

    // MARK: - Public Controls

    func setOverlayEnabled(_ enabled: Bool) {
        DispatchQueue.main.async {
            self.isOverlayEnabled = enabled
            if !enabled {
                self.fadeWorkItem?.cancel()
                self.targetCursorAlpha = 0
                self.targetWindowGlowAlpha = 0
                self.cursorAlpha = 0
                self.windowGlowAlpha = 0
                self.trailPoints.removeAll()
                self.ripples.removeAll()
                self.holdPulses.removeAll()
                self.hideHUD()
                self.pushStateToCanvases()
            } else {
                self.hudStatusText = "AGY · Overlay On"
                self.showHUD()
                self.refreshHUDContent()
                self.scheduleFadeOut(after: 2.5)
            }
        }
    }

    func setPaused(_ paused: Bool, reason: String?) {
        DispatchQueue.main.async {
            self.isPaused = paused
            self.pauseReason = reason
            if paused {
                self.fadeWorkItem?.cancel()
                self.hudStatusText = reason.map { "Paused · \($0)" } ?? "Paused"
                self.showHUD()
                self.refreshHUDContent()
            } else {
                self.hudStatusText = "AGY · Ready"
                self.refreshHUDContent()
                self.scheduleFadeOut(after: 4.0)
            }
        }
    }

    func updateStatus(_ text: String) {
        DispatchQueue.main.async {
            guard self.isOverlayEnabled && !self.isPaused else { return }
            self.fadeWorkItem?.cancel()
            self.hudStatusText = text
            self.showHUD()
            self.refreshHUDContent()
        }
    }

    func setWindowGlow(_ rectQuartz: CGRect?) {
        DispatchQueue.main.async {
            guard self.isOverlayEnabled else { return }
            self.fadeWorkItem?.cancel()
            if let rect = rectQuartz, rect.width > 10, rect.height > 10 {
                if self.windowGlowRect == nil {
                    self.windowGlowRect = rect
                }
                self.targetWindowGlowRect = rect
                self.targetWindowGlowAlpha = 1.0
            } else {
                self.targetWindowGlowAlpha = 0.0
            }
            self.ensureTimerRunning()
        }
    }

    func moveCursor(to pointQuartz: CGPoint, label: String = "AGY", duration: CFTimeInterval = 0.11) {
        DispatchQueue.main.async {
            guard self.isOverlayEnabled else { return }
            self.fadeWorkItem?.cancel()
            let start = self.currentCursor ?? CGPoint(
                x: pointQuartz.x - 40,
                y: pointQuartz.y - 30
            )
            self.animStartCursor = start
            self.animTargetCursor = pointQuartz
            self.animStartTime = CFAbsoluteTimeGetCurrent()
            self.animDuration = max(0.05, duration)
            self.cursorLabel = label
            self.targetCursorAlpha = 1.0
            if self.currentCursor == nil {
                self.currentCursor = start
                self.cursorAlpha = 0.3
            }
            self.showHUD()
            self.ensureTimerRunning()
        }
    }

    func showClickRipple(at pointQuartz: CGPoint, elementRectQuartz: CGRect? = nil, style: String = "left") {
        DispatchQueue.main.async {
            guard self.isOverlayEnabled else { return }
            self.fadeWorkItem?.cancel()
            let kind: RippleKind
            switch style {
            case "right": kind = .rightClick
            case "ax", "background": kind = .backgroundAX
            case "scroll": kind = .scroll
            default: kind = .leftClick
            }
            let now = CFAbsoluteTimeGetCurrent()
            self.ripples.append(RippleEffect(
                centerQuartz: pointQuartz,
                elementRectQuartz: elementRectQuartz,
                kind: kind,
                startTime: now
            ))
            if kind != .scroll {
                self.clickPressStartTime = now
            }
            self.targetCursorAlpha = 1.0
            self.ensureTimerRunning()
        }
    }

    func showHoldPulse(at pointQuartz: CGPoint, duration: CFTimeInterval) {
        DispatchQueue.main.async {
            guard self.isOverlayEnabled else { return }
            self.fadeWorkItem?.cancel()
            let now = CFAbsoluteTimeGetCurrent()
            self.holdPulses.append(HoldPulseEffect(centerQuartz: pointQuartz, startTime: now, duration: max(0.1, duration)))
            self.clickPressStartTime = now
            self.targetCursorAlpha = 1.0
            self.ensureTimerRunning()
        }
    }

    func endActivity(fadeAfter seconds: TimeInterval = 6.0) {
        DispatchQueue.main.async {
            if !self.isPaused {
                self.scheduleFadeOut(after: seconds)
            }
        }
    }

    func runDemoAnimation() {
        DispatchQueue.main.async {
            guard !self.isDemoRunning else { return }
            self.isDemoRunning = true
            self.fadeWorkItem?.cancel()

            let b = CGDisplayBounds(CGMainDisplayID())
            let p1 = CGPoint(x: b.midX - 180, y: b.midY - 60)
            let p2 = CGPoint(x: b.midX + 120, y: b.midY - 20)
            let p3 = CGPoint(x: b.midX, y: b.midY + 80)
            let demoBox = CGRect(x: p2.x - 45, y: p2.y - 18, width: 90, height: 36)

            self.updateStatus("AGY · Cursor demo")
            self.setWindowGlow(CGRect(x: b.midX - 240, y: b.midY - 120, width: 480, height: 260))
            self.moveCursor(to: p1, label: "AGY · Demo", duration: 0.35)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                self.moveCursor(to: p2, label: "AGY · Clicking", duration: 0.40)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
                self.showClickRipple(at: p2, elementRectQuartz: demoBox, style: "left")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.50) {
                self.moveCursor(to: p3, label: "AGY · Hold", duration: 0.35)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.85) {
                self.showHoldPulse(at: p3, duration: 0.55)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.45) {
                self.showClickRipple(at: p3, elementRectQuartz: CGRect(x: p3.x - 50, y: p3.y - 16, width: 100, height: 32), style: "ax")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.95) {
                self.isDemoRunning = false
                self.endActivity(fadeAfter: 1.5)
            }
        }
    }

    // MARK: - Internal HUD & Timer

    private func showHUD() {
        isHUDVisible = true
        hudFrameLock.lock()
        cachedHUDVisible = true
        hudFrameLock.unlock()
        repositionHUDPanel()
        hudPanel?.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hudPanel?.animator().alphaValue = 1.0
        }
    }

    private func hideHUD() {
        isHUDVisible = false
        hudFrameLock.lock()
        cachedHUDVisible = false
        hudFrameLock.unlock()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            hudPanel?.animator().alphaValue = 0.0
        }
    }

    private func cleanHUDMessage(_ raw: String) -> String {
        var msg = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["AGY · ", "API · ", "Autopilot "] {
            if msg.hasPrefix(prefix) {
                msg = String(msg.dropFirst(prefix.count))
                break
            }
        }
        return msg.isEmpty ? "Ready" : msg
    }

    private func refreshHUDContent() {
        guard let panel = hudPanel, let pill = hudPillView, let label = hudLabel, let button = hudButton else { return }

        let isAPI = (executionMode == "api") || hudStatusText.hasPrefix("API · ") || hudStatusText.hasPrefix("Autopilot ")
        let displayText = cleanHUDMessage(hudStatusText)
        label.stringValue = displayText

        // Dynamic pill width (390...540) to avoid cutting off useful text
        let textAttrs: [NSAttributedString.Key: Any] = [.font: label.font ?? NSFont.systemFont(ofSize: 13.5, weight: .medium)]
        let measuredWidth = ceil((displayText as NSString).size(withAttributes: textAttrs).width)
        let labelH = ceil(label.fittingSize.height)
        let btnWidth: CGFloat = isPaused ? 78 : 102
        let pad = HUDPillView.shadowPad
        let desiredWidth = max(390, min(540, 82 + measuredWidth + 18 + btnWidth + 12))
        let height: CGFloat = 44
        let panelWidth = desiredWidth + pad * 2
        let panelHeight = height + pad * 2

        panel.setContentSize(NSSize(width: panelWidth, height: panelHeight))
        pill.frame = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        pill.needsDisplay = true
        label.frame = NSRect(x: pad + 82, y: pad + round((height - labelH) / 2), width: desiredWidth - 82 - btnWidth - 20, height: labelH)
        button.frame = NSRect(x: pad + desiredWidth - btnWidth - 10, y: pad + (height - 26) / 2, width: btnWidth, height: 26)

        let centerParagraph = NSMutableParagraphStyle()
        centerParagraph.alignment = .center
        let btnAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: centerParagraph
        ]

        if isPaused {
            hudDot?.layer?.backgroundColor = NSColor(calibratedRed: 0.961, green: 0.620, blue: 0.043, alpha: 1).cgColor // #F59E0B
            hudBadge?.stringValue = "暂停"
            hudBadgeBg?.layer?.backgroundColor = NSColor(calibratedRed: 0.851, green: 0.467, blue: 0.024, alpha: 1).cgColor // #D97706
            pill.borderColor = NSColor(calibratedRed: 0.961, green: 0.620, blue: 0.043, alpha: 0.95)
            button.layer?.backgroundColor = NSColor(calibratedRed: 0.918, green: 0.345, blue: 0.047, alpha: 0.95).cgColor // #EA580C
            button.attributedTitle = NSAttributedString(string: "▶ 继续", attributes: btnAttrs)
        } else if isAPI {
            hudDot?.layer?.backgroundColor = NSColor(calibratedRed: 0.506, green: 0.549, blue: 0.973, alpha: 1).cgColor // #818CF8
            hudBadge?.stringValue = "API"
            hudBadgeBg?.layer?.backgroundColor = NSColor(calibratedRed: 0.388, green: 0.400, blue: 0.945, alpha: 1).cgColor // #6366F1
            pill.borderColor = NSColor(calibratedRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.92)
            button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            button.attributedTitle = NSAttributedString(string: "⏸ 暂停 Esc", attributes: btnAttrs)
        } else {
            hudDot?.layer?.backgroundColor = NSColor(calibratedRed: 0.220, green: 0.741, blue: 0.973, alpha: 1).cgColor // #38BDF8
            hudBadge?.stringValue = "AGY"
            hudBadgeBg?.layer?.backgroundColor = NSColor(calibratedRed: 0.008, green: 0.518, blue: 0.780, alpha: 1).cgColor // #0284C7
            pill.borderColor = NSColor(calibratedRed: 0.220, green: 0.741, blue: 0.973, alpha: 0.92)
            button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            button.attributedTitle = NSAttributedString(string: "⏸ 暂停 Esc", attributes: btnAttrs)
        }

        if let badge = hudBadge {
            let badgeH = ceil(badge.fittingSize.height)
            badge.frame = NSRect(x: 0, y: round((22 - badgeH) / 2), width: 42, height: badgeH)
        }

        repositionHUDPanel()
    }

    private func scheduleFadeOut(after seconds: TimeInterval) {
        fadeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if SafetyMonitor.shared.isAIActive || self.isPaused { return }
            self.targetCursorAlpha = 0
            self.targetWindowGlowAlpha = 0
            self.hideHUD()
            self.ensureTimerRunning()
        }
        fadeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func ensureTimerRunning() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tickAnimation()
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func tickAnimation() {
        let now = CFAbsoluteTimeGetCurrent()
        var needsMore = false

        // Cursor glide easing (cubic ease-out) + motion trail
        if let start = animStartCursor, let target = animTargetCursor {
            let progress = min(1.0, (now - animStartTime) / animDuration)
            let ease = 1.0 - pow(1.0 - progress, 3.0)
            let nextPt = CGPoint(
                x: start.x + (target.x - start.x) * ease,
                y: start.y + (target.y - start.y) * ease
            )
            currentCursor = nextPt
            trailPoints.append(TrailPoint(pointQuartz: nextPt, time: now))
            if trailPoints.count > 16 {
                trailPoints.removeFirst(trailPoints.count - 16)
            }
            if progress < 1.0 {
                needsMore = true
            } else {
                animStartCursor = nil
                animTargetCursor = nil
            }
        }

        // Prune expired trail points
        trailPoints.removeAll { (now - $0.time) > 0.22 }
        if !trailPoints.isEmpty {
            needsMore = true
        }

        // Tactile click press-scale dip (110ms: 1.0 -> 0.84 -> 1.0)
        if let pressStart = clickPressStartTime {
            let elapsed = now - pressStart
            if elapsed < 0.11 {
                let p = elapsed / 0.11
                cursorScale = CGFloat(1.0 - 0.16 * sin(p * .pi))
                needsMore = true
            } else {
                cursorScale = 1.0
                clickPressStartTime = nil
            }
        } else {
            cursorScale = 1.0
        }

        // Smooth window glow rect interpolation
        if let cur = windowGlowRect, let tgt = targetWindowGlowRect {
            let dx = tgt.origin.x - cur.origin.x
            let dy = tgt.origin.y - cur.origin.y
            let dw = tgt.size.width - cur.size.width
            let dh = tgt.size.height - cur.size.height
            if abs(dx) + abs(dy) + abs(dw) + abs(dh) > 1.0 {
                let k: CGFloat = 0.22
                windowGlowRect = CGRect(
                    x: cur.origin.x + dx * k,
                    y: cur.origin.y + dy * k,
                    width: cur.size.width + dw * k,
                    height: cur.size.height + dh * k
                )
                needsMore = true
            } else {
                windowGlowRect = tgt
            }
        }

        // Alpha transitions
        if abs(cursorAlpha - targetCursorAlpha) > 0.01 {
            let step: CGFloat = targetCursorAlpha > cursorAlpha ? 0.14 : 0.06
            cursorAlpha += (targetCursorAlpha > cursorAlpha ? step : -step)
            cursorAlpha = max(0, min(1, cursorAlpha))
            needsMore = true
        } else {
            cursorAlpha = targetCursorAlpha
            if cursorAlpha == 0 {
                currentCursor = nil
                trailPoints.removeAll()
            }
        }

        if abs(windowGlowAlpha - targetWindowGlowAlpha) > 0.01 {
            let step: CGFloat = targetWindowGlowAlpha > windowGlowAlpha ? 0.14 : 0.05
            windowGlowAlpha += (targetWindowGlowAlpha > windowGlowAlpha ? step : -step)
            windowGlowAlpha = max(0, min(1, windowGlowAlpha))
            needsMore = true
        } else {
            windowGlowAlpha = targetWindowGlowAlpha
            if windowGlowAlpha == 0 {
                windowGlowRect = nil
                targetWindowGlowRect = nil
            }
        }

        // Prune expired ripples & hold pulses
        ripples.removeAll { (now - $0.startTime) > $0.duration }
        if !ripples.isEmpty {
            needsMore = true
        }
        holdPulses.removeAll { (now - $0.startTime) > $0.duration }
        if !holdPulses.isEmpty {
            needsMore = true
        }

        pushStateToCanvases()

        if !needsMore {
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }

    private func pushStateToCanvases() {
        for view in canvasViews {
            view.cursorQuartz = currentCursor
            view.cursorLabel = cursorLabel
            view.cursorAlpha = cursorAlpha
            view.cursorScale = cursorScale
            view.trailPoints = trailPoints
            view.windowGlowRectQuartz = windowGlowRect
            view.windowGlowAlpha = windowGlowAlpha
            view.ripples = ripples
            view.holdPulses = holdPulses
            view.needsDisplay = true
        }
    }
}
