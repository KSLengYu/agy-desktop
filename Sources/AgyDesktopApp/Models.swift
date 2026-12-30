import Foundation
import Darwin
import CoreGraphics
import AppKit

let AGY_EVENT_MAGIC: Int64 = 0x41475931
let AGY_APP_VERSION = "0.4.0"

enum AgyPaths {
    static var runtimeDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agy-desktop", isDirectory: true)
    }

    static var socketPath: String {
        runtimeDir.appendingPathComponent("daemon.sock").path
    }

    static var shotsDir: URL {
        runtimeDir.appendingPathComponent("shots", isDirectory: true)
    }

    static var configPath: String {
        runtimeDir.appendingPathComponent("autopilot.json").path
    }

    static func ensureDirectories() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: runtimeDir.path) {
            try fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeDir.path)
        }
        if !fm.fileExists(atPath: shotsDir.path) {
            try fm.createDirectory(at: shotsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shotsDir.path)
        }
    }
}

// MARK: - Thread-safe Result Box for Semaphore Bridges

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ initial: T) {
        self._value = initial
    }

    func set(_ newValue: T) {
        lock.lock()
        _value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}

// MARK: - Persistent Config Store (preserves api_key & unknown keys, 0600)

final class AgyConfigStore {
    static let shared = AgyConfigStore()
    private let lock = NSLock()
    private struct FileStamp: Equatable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }
    private var cachedDict: [String: Any]?
    private var cachedStamp: FileStamp?
    private var cachedCorrupt = false
    private init() {}

    private func fileStamp(at path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(
            inode: UInt64(st.st_ino),
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private func loadRawDictLocked() -> (dict: [String: Any], corrupt: Bool) {
        let path = AgyPaths.configPath
        let stamp = fileStamp(at: path)
        if let stamp, stamp == cachedStamp, let cached = cachedDict {
            return (cached, cachedCorrupt)
        }
        if stamp == nil {
            cachedStamp = nil
            cachedDict = [:]
            cachedCorrupt = false
            return ([:], false)
        }
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            NSLog("AgyConfigStore: failed to parse %@; preserving existing file on disk", path)
            cachedStamp = stamp
            cachedDict = [:]
            cachedCorrupt = true
            return ([:], true)
        }
        cachedStamp = stamp
        cachedDict = obj
        cachedCorrupt = false
        return (obj, false)
    }

    private func saveSetting(key: String, value: Any) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try AgyPaths.ensureDirectories()
            let loaded = loadRawDictLocked()
            if loaded.corrupt {
                NSLog("AgyConfigStore: refusing to overwrite unparseable config at %@", AgyPaths.configPath)
                return
            }
            var dict = loaded.dict
            dict[key] = value
            let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            let url = URL(fileURLWithPath: AgyPaths.configPath)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            cachedDict = dict
            cachedCorrupt = false
            cachedStamp = fileStamp(at: url.path)
        } catch {
            NSLog("AgyConfigStore save error: %@", error.localizedDescription)
        }
    }

    var executionMode: String {
        lock.lock()
        defer { lock.unlock() }
        let dict = loadRawDictLocked().dict
        if let m = (dict["execution_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           m == "agy" || m == "api" {
            return m
        }
        let hasKey = !((dict["api_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasKey ? "api" : "agy"
    }

    func setExecutionMode(_ mode: String) {
        let normalized = (mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "api") ? "api" : "agy"
        saveSetting(key: "execution_mode", value: normalized)
    }

    var protectTerminals: Bool {
        lock.lock()
        defer { lock.unlock() }
        let dict = loadRawDictLocked().dict
        if let b = dict["protect_terminals"] as? Bool { return b }
        return true
    }

    func setProtectTerminals(_ enabled: Bool) {
        saveSetting(key: "protect_terminals", value: enabled)
    }

    var pauseOnMouseMove: Bool {
        lock.lock()
        defer { lock.unlock() }
        let dict = loadRawDictLocked().dict
        if let b = dict["pause_on_mouse_move"] as? Bool { return b }
        return true
    }

    func setPauseOnMouseMove(_ enabled: Bool) {
        saveSetting(key: "pause_on_mouse_move", value: enabled)
    }
}

// MARK: - Coordinate Helpers (Quartz global logical points <-> AppKit coordinates)

@inline(__always)
func primaryDisplayHeight() -> CGFloat {
    return CGDisplayBounds(CGMainDisplayID()).height
}

@inline(__always)
func quartzToAppKitPoint(_ pt: CGPoint) -> NSPoint {
    let h = primaryDisplayHeight()
    return NSPoint(x: pt.x, y: h - pt.y)
}

@inline(__always)
func quartzToAppKitRect(_ rect: CGRect) -> NSRect {
    let h = primaryDisplayHeight()
    return NSRect(x: rect.origin.x, y: h - rect.origin.y - rect.size.height, width: rect.size.width, height: rect.size.height)
}

@inline(__always)
func appKitToQuartzPoint(_ pt: NSPoint) -> CGPoint {
    let h = primaryDisplayHeight()
    return CGPoint(x: pt.x, y: h - pt.y)
}

// MARK: - DTOs

struct RectDTO: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = (x * 10).rounded() / 10
        self.y = (y * 10).rounded() / 10
        self.width = (width * 10).rounded() / 10
        self.height = (height * 10).rounded() / 10
    }

    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    var center: CGPoint {
        CGPoint(x: x + width / 2.0, y: y + height / 2.0)
    }
}

struct SizeDTO: Codable, Equatable {
    let width: Int
    let height: Int
}

struct WindowInfoDTO: Codable {
    let windowId: UInt32
    let pid: Int32
    let app: String
    let bundleId: String?
    let title: String
    let bounds: RectDTO
    let layer: Int
    let isOnScreen: Bool
    let isFrontmost: Bool
    let isMinimized: Bool
    let isPopup: Bool

    init(
        windowId: UInt32,
        pid: Int32,
        app: String,
        bundleId: String?,
        title: String,
        bounds: RectDTO,
        layer: Int,
        isOnScreen: Bool,
        isFrontmost: Bool,
        isMinimized: Bool,
        isPopup: Bool = false
    ) {
        self.windowId = windowId
        self.pid = pid
        self.app = app
        self.bundleId = bundleId
        self.title = title
        self.bounds = bounds
        self.layer = layer
        self.isOnScreen = isOnScreen
        self.isFrontmost = isFrontmost
        self.isMinimized = isMinimized
        self.isPopup = isPopup
    }

    enum CodingKeys: String, CodingKey {
        case windowId = "window_id"
        case pid
        case app
        case bundleId = "bundle_id"
        case title
        case bounds
        case layer
        case isOnScreen = "is_on_screen"
        case isFrontmost = "is_frontmost"
        case isMinimized = "is_minimized"
        case isPopup = "is_popup"
    }
}

struct UIElementDTO: Codable {
    let ref: String
    let role: String
    let subrole: String?
    let title: String?
    let label: String?
    let value: String?
    let placeholder: String?
    let enabled: Bool
    let focused: Bool
    let bounds: RectDTO
    let actions: [String]
    let inWebArea: Bool

    enum CodingKeys: String, CodingKey {
        case ref
        case role
        case subrole
        case title
        case label
        case value
        case placeholder
        case enabled
        case focused
        case bounds
        case actions
        case inWebArea = "in_web_area"
    }
}

struct SnapshotResultDTO: Codable {
    let snapshotId: String
    let window: WindowInfoDTO
    let elementCount: Int
    let truncated: Bool
    let ocrUsed: Bool
    let elements: [UIElementDTO]
    let text: String

    enum CodingKeys: String, CodingKey {
        case snapshotId = "snapshot_id"
        case window
        case elementCount = "element_count"
        case truncated
        case ocrUsed = "ocr_used"
        case elements
        case text
    }
}

struct ScreenshotResultDTO: Codable {
    let path: String
    let base64Jpeg: String?
    let mimeType: String?
    let captureBounds: RectDTO
    let imageSize: SizeDTO
    let windowId: UInt32?
    let app: String?
    let annotated: Bool
    let grid: Bool
    let snapshotId: String?
    let snapshotText: String?

    enum CodingKeys: String, CodingKey {
        case path
        case base64Jpeg = "base64_jpeg"
        case mimeType = "mime_type"
        case captureBounds = "capture_bounds"
        case imageSize = "image_size"
        case windowId = "window_id"
        case app
        case annotated
        case grid
        case snapshotId = "snapshot_id"
        case snapshotText = "snapshot_text"
    }
}

struct DaemonStatusDTO: Codable {
    let version: String
    let pid: Int32
    let socketPath: String
    let accessibilityGranted: Bool
    let screenRecordingGranted: Bool
    let eventTapActive: Bool
    let paused: Bool
    let pauseReason: String?
    let aiActive: Bool
    let lastAction: String?
    let activeSnapshotId: String?
    let executionMode: String
    let protectTerminals: Bool
    let pauseOnMouseMove: Bool
    let primaryDisplayBounds: RectDTO

    enum CodingKeys: String, CodingKey {
        case version
        case pid
        case socketPath = "socket_path"
        case accessibilityGranted = "accessibility_granted"
        case screenRecordingGranted = "screen_recording_granted"
        case eventTapActive = "event_tap_active"
        case paused
        case pauseReason = "pause_reason"
        case aiActive = "ai_active"
        case lastAction = "last_action"
        case activeSnapshotId = "active_snapshot_id"
        case executionMode = "execution_mode"
        case protectTerminals = "protect_terminals"
        case pauseOnMouseMove = "pause_on_mouse_move"
        case primaryDisplayBounds = "primary_display_bounds"
    }
}

// MARK: - Error & JSON-RPC Envelope

struct DesktopError: Error, LocalizedError {
    let code: String
    let message: String
    let details: [String: AnyCodable]?

    init(_ code: String, _ message: String, details: [String: AnyCodable]? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    var errorDescription: String? { message }
}

struct RPCRequest: Decodable {
    let id: AnyCodable?
    let method: String
    let params: [String: AnyCodable]?
}

struct RPCErrorPayload: Encodable {
    let code: String
    let message: String
    let details: [String: AnyCodable]?
}

struct RPCResponse: Encodable {
    let id: AnyCodable?
    let ok: Bool
    let result: AnyCodable?
    let error: RPCErrorPayload?

    static func success(id: AnyCodable?, value: AnyCodable) -> RPCResponse {
        RPCResponse(id: id, ok: true, result: value, error: nil)
    }

    static func failure(id: AnyCodable?, code: String, message: String, details: [String: AnyCodable]? = nil) -> RPCResponse {
        RPCResponse(id: id, ok: false, result: nil, error: RPCErrorPayload(code: code, message: message, details: details))
    }
}

// MARK: - AnyCodable

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    static func fromEncodable<T: Encodable>(_ obj: T) throws -> AnyCodable {
        let data = try JSONEncoder().encode(obj)
        let decoded = try JSONDecoder().decode(AnyCodable.self, from: data)
        return decoded
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            self.value = bool
        } else if let int = try? container.decode(Int.self) {
            self.value = int
        } else if let double = try? container.decode(Double.self) {
            self.value = double
        } else if let string = try? container.decode(String.self) {
            self.value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            self.value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            self.value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let int32 as Int32:
            try container.encode(Int(int32))
        case let uint32 as UInt32:
            try container.encode(UInt64(uint32))
        case let int64 as Int64:
            try container.encode(int64)
        case let double as Double:
            try container.encode(double)
        case let float as Float:
            try container.encode(Double(float))
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }

    var stringValue: String? { value as? String }
    var boolValue: Bool? { value as? Bool }
    var intValue: Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite, d >= Double(Int.min), d < Double(Int.max) { return Int(d) }
        if let i64 = value as? Int64 { return Int(exactly: i64) }
        return nil
    }
    var uint32Value: UInt32? {
        intValue.flatMap { UInt32(exactly: $0) }
    }
    var int32Value: Int32? {
        intValue.flatMap { Int32(exactly: $0) }
    }
    var doubleValue: Double? {
        if let d = value as? Double, d.isFinite { return d }
        if let i = value as? Int { return Double(i) }
        return nil
    }
    var arrayValue: [AnyCodable]? {
        guard let arr = value as? [Any] else { return nil }
        return arr.map { AnyCodable($0) }
    }
    var stringArrayValue: [String]? {
        if let arr = value as? [String] { return arr }
        if let arr = value as? [Any] {
            return arr.compactMap { $0 as? String }
        }
        return nil
    }
    var dictValue: [String: AnyCodable]? {
        guard let dict = value as? [String: Any] else { return nil }
        return dict.mapValues { AnyCodable($0) }
    }
}

extension Dictionary where Key == String, Value == AnyCodable {
    func string(_ key: String) -> String? { self[key]?.stringValue }
    func bool(_ key: String) -> Bool? { self[key]?.boolValue }
    func int(_ key: String) -> Int? { self[key]?.intValue }
    func uint32(_ key: String) -> UInt32? { self[key]?.uint32Value }
    func int32(_ key: String) -> Int32? { self[key]?.int32Value }
    func double(_ key: String) -> Double? { self[key]?.doubleValue }
    func strings(_ key: String) -> [String]? { self[key]?.stringArrayValue }
    func dict(_ key: String) -> [String: AnyCodable]? { self[key]?.dictValue }
    func array(_ key: String) -> [AnyCodable]? { self[key]?.arrayValue }
}
