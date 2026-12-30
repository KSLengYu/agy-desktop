import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import UniformTypeIdentifiers

final class ScreenCaptureEngine {
    static let shared = ScreenCaptureEngine()

    private let lock = NSLock()
    private var lastCaptureBounds: CGRect?
    private var lastImageSize: CGSize?
    private var shotSeq: UInt64 = 0
    private let maxShotsKept = 50

    private init() {}

    func isScreenRecordingGranted() -> Bool {
        return CGPreflightScreenCaptureAccess()
    }

    func requirePermission() throws {
        if !CGPreflightScreenCaptureAccess() {
            throw DesktopError(
                "screen_recording_permission_required",
                "Screen Recording permission is required. Click the AgyDesktop menu bar icon -> Grant Screen Recording, or enable AgyDesktop in System Settings > Privacy & Security > Screen Recording."
            )
        }
    }

    func resolveImagePoint(x: Double, y: Double) throws -> CGPoint {
        lock.lock()
        let bounds = lastCaptureBounds
        let imgSize = lastImageSize
        lock.unlock()

        guard let bounds, let imgSize, imgSize.width > 0, imgSize.height > 0 else {
            throw DesktopError("no_previous_screenshot", "coord_space='image' requires a previous desktop_screenshot call.")
        }
        let gx = bounds.origin.x + (CGFloat(x) / imgSize.width) * bounds.size.width
        let gy = bounds.origin.y + (CGFloat(y) / imgSize.height) * bounds.size.height
        return CGPoint(x: gx, y: gy)
    }

    func captureWindowForOCR(window: WindowInfoDTO) throws -> (image: CGImage, captureBounds: CGRect) {
        try requirePermission()
        let ownWindowIds = OverlayManager.shared.ownWindowNumbers()
        let content = try fetchShareableContent()

        if window.isFrontmost, let scDisplay = pickDisplay(from: content.displays, containing: window.bounds.cgRect, preferredIndex: nil) {
            let cropQ = window.bounds.cgRect.intersection(scDisplay.frame)
            if !cropQ.isNull && cropQ.width >= 4 && cropQ.height >= 4 {
                let excluded = content.windows.filter { ownWindowIds.contains($0.windowID) }
                let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(
                    x: cropQ.origin.x - scDisplay.frame.origin.x,
                    y: cropQ.origin.y - scDisplay.frame.origin.y,
                    width: cropQ.size.width,
                    height: cropQ.size.height
                )
                let outSize = scaledSize(for: cropQ.size, maxDimension: 1280)
                config.width = max(1, Int(outSize.width))
                config.height = max(1, Int(outSize.height))
                config.showsCursor = false
                config.capturesAudio = false

                let img = try captureWithSCScreenshotManager(filter: filter, config: config)
                return (img, cropQ)
            }
        }

        guard let scWin = content.windows.first(where: { $0.windowID == window.windowId }) else {
            throw DesktopError("sc_window_not_found", "Window \(window.windowId) (\(window.app)) is not available in ScreenCaptureKit")
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let targetSize = scaledSize(for: scWin.frame.size, maxDimension: 1280)
        let config = SCStreamConfiguration()
        config.width = max(1, Int(targetSize.width))
        config.height = max(1, Int(targetSize.height))
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsDisplay = true
        let img = try captureWithSCScreenshotManager(filter: filter, config: config)
        return (img, scWin.frame)
    }

    func capture(
        windowId: UInt32? = nil,
        app: String? = nil,
        displayIndex: Int? = nil,
        region: CGRect? = nil,
        maxDimension: Int = 960,
        quality: Double = 0.65,
        format: String = "jpeg",
        includePopups: Bool = true,
        grid: Bool = false,
        ocr: String = "auto",
        annotate: Bool = false,
        returnImage: Bool = true
    ) throws -> ScreenshotResultDTO {
        try requirePermission()

        let clampedMax = max(320, min(2560, maxDimension))
        let clampedQuality = CGFloat(max(0.3, min(0.95, quality)))
        let ownWindowIds = OverlayManager.shared.ownWindowNumbers()

        // Fetch shareable content synchronously via semaphore
        let content = try fetchShareableContent()

        var cgImage: CGImage
        var captureBounds: CGRect
        var resolvedWindowId: UInt32?
        var resolvedApp: String?
        var snapshotResult: SnapshotResultDTO?

        if let region = region, region.width > 2, region.height > 2 {
            guard let scDisplay = pickDisplay(from: content.displays, containing: region, preferredIndex: displayIndex) else {
                throw DesktopError("display_not_found", "No matching display found for region capture")
            }
            let clampedRegion = region.intersection(scDisplay.frame)
            guard !clampedRegion.isNull && clampedRegion.width >= 2 && clampedRegion.height >= 2 else {
                throw DesktopError("invalid_region", "Requested region does not intersect display bounds")
            }
            let excluded = content.windows.filter { ownWindowIds.contains($0.windowID) }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(
                x: clampedRegion.origin.x - scDisplay.frame.origin.x,
                y: clampedRegion.origin.y - scDisplay.frame.origin.y,
                width: clampedRegion.size.width,
                height: clampedRegion.size.height
            )
            let outSize = scaledSize(for: clampedRegion.size, maxDimension: clampedMax)
            config.width = max(1, Int(outSize.width))
            config.height = max(1, Int(outSize.height))
            config.showsCursor = false
            config.capturesAudio = false

            cgImage = try captureWithSCScreenshotManager(filter: filter, config: config)
            captureBounds = clampedRegion
        } else if windowId != nil || (app != nil && !app!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            guard let targetWin = WindowManager.shared.findWindow(windowId: windowId, app: app) else {
                throw DesktopError("window_not_found", "No matching on-screen window found for screenshot")
            }
            resolvedWindowId = targetWin.windowId
            resolvedApp = targetWin.app

            if includePopups && targetWin.isFrontmost,
               let scDisplay = pickDisplay(from: content.displays, containing: targetWin.bounds.cgRect, preferredIndex: displayIndex) {
                let padded = targetWin.bounds.cgRect.insetBy(dx: -16, dy: -16).intersection(scDisplay.frame)
                guard !padded.isNull && padded.width >= 2 && padded.height >= 2 else {
                    throw DesktopError("invalid_region", "Window bounds do not intersect display")
                }
                let excluded = content.windows.filter { ownWindowIds.contains($0.windowID) }
                let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(
                    x: padded.origin.x - scDisplay.frame.origin.x,
                    y: padded.origin.y - scDisplay.frame.origin.y,
                    width: padded.size.width,
                    height: padded.size.height
                )
                let outSize = scaledSize(for: padded.size, maxDimension: clampedMax)
                config.width = max(1, Int(outSize.width))
                config.height = max(1, Int(outSize.height))
                config.showsCursor = false
                config.capturesAudio = false

                cgImage = try captureWithSCScreenshotManager(filter: filter, config: config)
                captureBounds = padded
            } else {
                guard let scWin = content.windows.first(where: { $0.windowID == targetWin.windowId }) else {
                    throw DesktopError("sc_window_not_found", "Window \(targetWin.windowId) (\(targetWin.app)) is not available in ScreenCaptureKit")
                }
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                let winFrame = scWin.frame
                let targetSize = scaledSize(for: winFrame.size, maxDimension: clampedMax)
                let config = SCStreamConfiguration()
                config.width = max(1, Int(targetSize.width))
                config.height = max(1, Int(targetSize.height))
                config.showsCursor = false
                config.capturesAudio = false
                config.ignoreShadowsDisplay = true

                cgImage = try captureWithSCScreenshotManager(filter: filter, config: config)
                captureBounds = winFrame
            }

            if annotate && AXIsProcessTrusted() {
                snapshotResult = try? AccessibilityEngine.shared.snapshotUI(
                    windowId: targetWin.windowId,
                    maxElements: 120,
                    maxDepth: 12,
                    includeText: false,
                    ocr: ocr,
                    preCapturedImage: cgImage,
                    preCapturedBounds: captureBounds,
                    updateDiffBaseline: false
                )
            }
        } else {
            guard let scDisplay = pickDisplay(from: content.displays, containing: nil, preferredIndex: displayIndex) else {
                throw DesktopError("display_not_found", "No display available for capture")
            }
            let excluded = content.windows.filter { ownWindowIds.contains($0.windowID) }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            let targetSize = scaledSize(for: scDisplay.frame.size, maxDimension: clampedMax)
            let config = SCStreamConfiguration()
            config.width = max(1, Int(targetSize.width))
            config.height = max(1, Int(targetSize.height))
            config.showsCursor = false
            config.capturesAudio = false

            cgImage = try captureWithSCScreenshotManager(filter: filter, config: config)
            captureBounds = scDisplay.frame

            if annotate && AXIsProcessTrusted() {
                if let frontWin = WindowManager.shared.findWindow(windowId: nil, pid: nil, app: nil) {
                    resolvedWindowId = frontWin.windowId
                    resolvedApp = frontWin.app
                    let cropped = cropImage(cgImage, imageBounds: captureBounds, to: frontWin.bounds.cgRect)
                    snapshotResult = try? AccessibilityEngine.shared.snapshotUI(
                        windowId: frontWin.windowId,
                        maxElements: 120,
                        maxDepth: 12,
                        includeText: false,
                        ocr: ocr,
                        preCapturedImage: cropped?.image,
                        preCapturedBounds: cropped?.bounds,
                        updateDiffBaseline: false
                    )
                }
            }
        }

        // Draw optional coordinate grid ruler first (so badges stay crisp above grid)
        if grid {
            cgImage = drawGridRuler(on: cgImage)
        }

        // Annotate with Set-of-Mark badges if requested
        if annotate, let snap = snapshotResult, !snap.elements.isEmpty {
            cgImage = drawAnnotations(on: cgImage, captureBounds: captureBounds, elements: snap.elements)
        }

        let imgSize = CGSize(width: cgImage.width, height: cgImage.height)
        lock.lock()
        lastCaptureBounds = captureBounds
        lastImageSize = imgSize
        lock.unlock()

        // Encode JPEG or PNG
        let usePNG = (format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "png")
        let encodedData: Data
        let ext: String
        let mime: String
        if usePNG {
            guard let pngData = encodePNG(cgImage) else {
                throw DesktopError("png_encode_failed", "Failed to encode screenshot as PNG")
            }
            encodedData = pngData
            ext = "png"
            mime = "image/png"
        } else {
            guard let jpegData = encodeJPEG(cgImage, quality: clampedQuality) else {
                throw DesktopError("jpeg_encode_failed", "Failed to encode screenshot as JPEG")
            }
            encodedData = jpegData
            ext = "jpg"
            mime = "image/jpeg"
        }

        // Save to ~/.agy-desktop/shots/
        try AgyPaths.ensureDirectories()
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        lock.lock()
        shotSeq &+= 1
        let seq = shotSeq
        lock.unlock()
        let shotURL = AgyPaths.shotsDir.appendingPathComponent("shot-\(ms)-\(seq).\(ext)")
        try encodedData.write(to: shotURL, options: .atomic)
        pruneOldShots()

        return ScreenshotResultDTO(
            path: shotURL.path,
            base64Jpeg: returnImage ? encodedData.base64EncodedString() : nil,
            mimeType: mime,
            captureBounds: RectDTO(captureBounds),
            imageSize: SizeDTO(width: cgImage.width, height: cgImage.height),
            windowId: resolvedWindowId,
            app: resolvedApp,
            annotated: annotate && snapshotResult != nil,
            grid: grid,
            snapshotId: snapshotResult?.snapshotId,
            snapshotText: snapshotResult?.text
        )
    }

    // MARK: - ScreenCaptureKit Async Bridges

    private func fetchShareableContent() throws -> SCShareableContent {
        let sem = DispatchSemaphore(value: 0)
        let box = LockedBox<Result<SCShareableContent, Error>?>(nil)
        Task.detached {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                box.set(.success(content))
            } catch {
                box.set(.failure(error))
            }
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + 8.0)
        if waited == .timedOut {
            throw DesktopError("screencapture_timeout", "Timed out waiting for SCShareableContent")
        }
        switch box.get() {
        case .success(let content):
            return content
        case .failure(let err):
            throw DesktopError("screen_recording_permission_required", "ScreenCaptureKit error: \(err.localizedDescription). Check Screen Recording permission for AgyDesktop.")
        case .none:
            throw DesktopError("screencapture_failed", "SCShareableContent returned nil")
        }
    }

    private func captureWithSCScreenshotManager(filter: SCContentFilter, config: SCStreamConfiguration) throws -> CGImage {
        let sem = DispatchSemaphore(value: 0)
        let box = LockedBox<Result<CGImage, Error>?>(nil)
        Task.detached {
            do {
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                box.set(.success(img))
            } catch {
                box.set(.failure(error))
            }
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + 10.0)
        if waited == .timedOut {
            throw DesktopError("screencapture_timeout", "Timed out waiting for SCScreenshotManager.captureImage")
        }
        switch box.get() {
        case .success(let img):
            return img
        case .failure(let err):
            throw DesktopError("screencapture_failed", "Screen capture failed: \(err.localizedDescription)")
        case .none:
            throw DesktopError("screencapture_failed", "SCScreenshotManager returned nil image")
        }
    }

    private func cropImage(_ image: CGImage, imageBounds: CGRect, to targetBounds: CGRect) -> (image: CGImage, bounds: CGRect)? {
        let clipped = targetBounds.intersection(imageBounds)
        guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4,
              imageBounds.width > 0, imageBounds.height > 0 else {
            return nil
        }
        let scaleX = CGFloat(image.width) / imageBounds.width
        let scaleY = CGFloat(image.height) / imageBounds.height
        let pxRect = CGRect(
            x: floor((clipped.origin.x - imageBounds.origin.x) * scaleX),
            y: floor((clipped.origin.y - imageBounds.origin.y) * scaleY),
            width: ceil(clipped.width * scaleX),
            height: ceil(clipped.height * scaleY)
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !pxRect.isNull, pxRect.width >= 4, pxRect.height >= 4,
              let sub = image.cropping(to: pxRect) else {
            return nil
        }
        return (sub, clipped)
    }

    private func pickDisplay(from displays: [SCDisplay], containing region: CGRect?, preferredIndex: Int?) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }
        if let region {
            let center = CGPoint(x: region.midX, y: region.midY)
            if let hit = displays.first(where: { $0.frame.contains(center) }) {
                return hit
            }
        }
        if let idx = preferredIndex, idx >= 0 && idx < displays.count {
            return displays[idx]
        }
        let mainId = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainId }) ?? displays.first
    }

    private func scaledSize(for size: CGSize, maxDimension: Int) -> CGSize {
        let maxD = CGFloat(maxDimension)
        let longest = max(size.width, size.height)
        guard longest > 1 else { return CGSize(width: 640, height: 480) }
        if longest <= maxD {
            return CGSize(width: round(size.width), height: round(size.height))
        }
        let ratio = maxD / longest
        return CGSize(width: max(1, round(size.width * ratio)), height: max(1, round(size.height * ratio)))
    }

    // MARK: - Coordinate Grid Ruler & Set-of-Mark Annotation

    private func drawGridRuler(on image: CGImage) -> CGImage {
        let width = image.width
        let height = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let step = 100
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.35))
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])

        var x = step
        while x < width {
            ctx.move(to: CGPoint(x: CGFloat(x) + 0.5, y: 0))
            ctx.addLine(to: CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(height)))
            x += step
        }
        var y = step
        while y < height {
            let cy = CGFloat(height - y) - 0.5
            ctx.move(to: CGPoint(x: 0, y: cy))
            ctx.addLine(to: CGPoint(x: CGFloat(width), y: cy))
            y += step
        }
        ctx.strokePath()
        ctx.restoreGState()

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]

        func drawTag(_ text: String, x: CGFloat, yBottom: CGFloat) {
            let sz = (text as NSString).size(withAttributes: attrs)
            let pw = sz.width + 6
            let ph = sz.height + 2
            let rect = NSRect(x: max(1, min(CGFloat(width) - pw - 1, x)), y: max(1, min(CGFloat(height) - ph - 1, yBottom)), width: pw, height: ph)
            let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.16, alpha: 0.80).setFill()
            path.fill()
            (text as NSString).draw(at: NSPoint(x: rect.minX + 3, y: rect.minY + 1), withAttributes: attrs)
        }

        // Top edge X labels (image top = CGContext y = height)
        x = step
        while x < width {
            drawTag("\(x)", x: CGFloat(x) - 10, yBottom: CGFloat(height) - 16)
            x += step
        }
        // Left edge Y labels (image Y increases downward)
        y = step
        while y < height {
            drawTag("\(y)", x: 2, yBottom: CGFloat(height - y) - 7)
            y += step
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? image
    }

    private func drawAnnotations(on image: CGImage, captureBounds: CGRect, elements: [UIElementDTO]) -> CGImage {
        let width = image.width
        let height = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scaleX = CGFloat(width) / max(1, captureBounds.width)
        let scaleY = CGFloat(height) / max(1, captureBounds.height)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let badgeFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .bold)
        let axPalette: [NSColor] = [
            NSColor(calibratedRed: 0.055, green: 0.647, blue: 0.914, alpha: 1), // cyan
            NSColor(calibratedRed: 0.063, green: 0.725, blue: 0.506, alpha: 1), // emerald
            NSColor(calibratedRed: 0.961, green: 0.620, blue: 0.043, alpha: 1), // amber
            NSColor(calibratedRed: 0.659, green: 0.333, blue: 0.969, alpha: 1)  // purple
        ]
        let ocrColor = NSColor(calibratedRed: 0.957, green: 0.247, blue: 0.369, alpha: 1) // rose/coral #F43F5E

        for (idx, el) in elements.enumerated() {
            let r = el.bounds.cgRect
            if !r.intersects(captureBounds) { continue }
            let clamped = r.intersection(captureBounds)
            if clamped.width < 4 || clamped.height < 4 { continue }

            // Convert Quartz top-left rect -> CGContext bottom-left pixel rect
            let pxX = (clamped.origin.x - captureBounds.origin.x) * scaleX
            let pxW = clamped.width * scaleX
            let pxH = clamped.height * scaleY
            let pxY = CGFloat(height) - (clamped.origin.y - captureBounds.origin.y) * scaleY - pxH
            let drawRect = NSRect(x: pxX, y: pxY, width: pxW, height: pxH)

            let color = (el.role == "OCRText") ? ocrColor : axPalette[idx % axPalette.count]
            let boxPath = NSBezierPath(roundedRect: drawRect, xRadius: 3, yRadius: 3)
            color.withAlphaComponent(el.role == "OCRText" ? 0.08 : 0.10).setFill()
            boxPath.fill()
            color.withAlphaComponent(0.92).setStroke()
            boxPath.lineWidth = 1.6
            boxPath.stroke()

            let label = el.ref
            let attrs: [NSAttributedString.Key: Any] = [
                .font: badgeFont,
                .foregroundColor: NSColor.white
            ]
            let textSize = (label as NSString).size(withAttributes: attrs)
            let pillW = textSize.width + 6
            let pillH = textSize.height + 2
            var pillX = drawRect.minX
            var pillY = drawRect.maxY - pillH
            if pillX + pillW > CGFloat(width) { pillX = CGFloat(width) - pillW - 1 }
            if pillX < 1 { pillX = 1 }
            if pillY + pillH > CGFloat(height) { pillY = CGFloat(height) - pillH - 1 }
            if pillY < 1 { pillY = 1 }

            let pillRect = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 3, yRadius: 3)
            color.withAlphaComponent(0.95).setFill()
            pillPath.fill()
            (label as NSString).draw(at: NSPoint(x: pillX + 3, y: pillY + 1), withAttributes: attrs)
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? image
    }

    private func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func pruneOldShots() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: AgyPaths.shotsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        if files.count <= maxShotsKept { return }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for stale in sorted.dropFirst(maxShotsKept) {
            try? fm.removeItem(at: stale)
        }
    }
}
