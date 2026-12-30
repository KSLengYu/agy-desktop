import CoreGraphics
import Foundation
import Vision

struct OCRElementRecord {
    let ref: String
    let snapshotId: String
    let text: String
    let confidence: Float
    let frame: CGRect
    let windowId: UInt32
    let pid: Int32
    let windowBounds: CGRect
}

final class OCREngine {
    static let shared = OCREngine()

    private let lock = NSLock()
    private var ocrRefMap: [String: OCRElementRecord] = [:]

    private init() {}

    func clearRefs() {
        lock.lock()
        ocrRefMap.removeAll()
        lock.unlock()
    }

    func resolveRef(_ ref: String) -> OCRElementRecord? {
        let key = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }
        return ocrRefMap[key]
    }

    func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: nil,
                      width: 64,
                      height: 32,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
            guard let dummy = ctx.makeImage() else { return }
            let req = VNRecognizeTextRequest()
            req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: dummy, orientation: .up, options: [:])
            try? handler.perform([req])
        }
    }

    func recognize(
        image: CGImage,
        captureBounds: CGRect,
        windowId: UInt32,
        pid: Int32,
        windowBounds: CGRect,
        snapshotId: String,
        excludedRects: [CGRect] = [],
        query: String? = nil,
        maxElements: Int = 150
    ) throws -> (records: [OCRElementRecord], dtos: [UIElementDTO]) {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.012

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([request])

        guard let observations = request.results, !observations.isEmpty else {
            lock.lock()
            ocrRefMap.removeAll()
            lock.unlock()
            return ([], [])
        }

        let queryLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let clampedMax = max(1, min(400, maxElements))

        struct Candidate {
            let text: String
            let confidence: Float
            let frame: CGRect
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let trimmed = top.string
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if top.confidence < 0.25 { continue }

            let bbox = obs.boundingBox
            let gx = captureBounds.origin.x + bbox.origin.x * captureBounds.size.width
            let gy = captureBounds.origin.y + (1.0 - bbox.origin.y - bbox.size.height) * captureBounds.size.height
            let gw = bbox.size.width * captureBounds.size.width
            let gh = bbox.size.height * captureBounds.size.height
            if gw < 4 || gh < 4 { continue }

            let frame = CGRect(x: gx, y: gy, width: gw, height: gh)

            // Skip password/secure field regions
            let overlapsSecure = excludedRects.contains { $0.intersects(frame) }
            if overlapsSecure { continue }

            if let q = queryLower, !q.isEmpty, !trimmed.lowercased().contains(q) {
                continue
            }

            candidates.append(Candidate(text: trimmed, confidence: top.confidence, frame: frame))
        }

        // Reading order: row-bucketed by 14pt, then left-to-right
        candidates.sort { a, b in
            let rowA = Int((a.frame.origin.y / 14.0).rounded())
            let rowB = Int((b.frame.origin.y / 14.0).rounded())
            if rowA != rowB { return rowA < rowB }
            return a.frame.origin.x < b.frame.origin.x
        }

        var records: [OCRElementRecord] = []
        var dtos: [UIElementDTO] = []
        var newMap: [String: OCRElementRecord] = [:]

        for (idx, c) in candidates.prefix(clampedMax).enumerated() {
            let ref = "o\(idx + 1)"
            let rec = OCRElementRecord(
                ref: ref,
                snapshotId: snapshotId,
                text: c.text,
                confidence: c.confidence,
                frame: c.frame,
                windowId: windowId,
                pid: pid,
                windowBounds: windowBounds
            )
            records.append(rec)
            newMap[ref] = rec
            dtos.append(UIElementDTO(
                ref: ref,
                role: "OCRText",
                subrole: nil,
                title: c.text,
                label: nil,
                value: nil,
                placeholder: nil,
                enabled: true,
                focused: false,
                bounds: RectDTO(c.frame),
                actions: [],
                inWebArea: false
            ))
        }

        lock.lock()
        ocrRefMap = newMap
        lock.unlock()

        return (records, dtos)
    }
}
