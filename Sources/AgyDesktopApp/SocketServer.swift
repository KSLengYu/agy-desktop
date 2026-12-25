import Foundation
import Darwin

final class SocketServer {
    private let socketPath: String
    private var serverFD: Int32 = -1
    private var acceptQueue = DispatchQueue(label: "dev.agy.desktop.socket.accept", qos: .userInteractive)
    private var clientQueue = DispatchQueue(label: "dev.agy.desktop.socket.clients", qos: .userInitiated, attributes: .concurrent)
    private var running = false
    private let handler: (RPCRequest) -> RPCResponse

    init(socketPath: String, handler: @escaping (RPCRequest) -> RPCResponse) {
        self.socketPath = socketPath
        self.handler = handler
    }

    static func isExistingDaemonAlive(at path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, len)
            }
        }
        return res == 0
    }

    func start() throws -> Bool {
        try AgyPaths.ensureDirectories()

        if FileManager.default.fileExists(atPath: socketPath) {
            if SocketServer.isExistingDaemonAlive(at: socketPath) {
                return false
            }
            unlink(socketPath)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DesktopError("socket_error", "socket() failed: \(String(cString: strerror(errno)))")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw DesktopError("socket_error", "Socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }

        let bindLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, bindLen)
            }
        }
        guard bindRes == 0 else {
            let errStr = String(cString: strerror(errno))
            close(fd)
            throw DesktopError("socket_error", "bind(\(socketPath)) failed: \(errStr)")
        }

        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            let errStr = String(cString: strerror(errno))
            close(fd)
            unlink(socketPath)
            throw DesktopError("socket_error", "listen() failed: \(errStr)")
        }

        serverFD = fd
        running = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
        return true
    }

    func stop() {
        running = false
        if serverFD >= 0 {
            close(serverFD)
            serverFD = -1
        }
        unlink(socketPath)
    }

    private func acceptLoop() {
        while running && serverFD >= 0 {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(serverFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                if errno == EINTR { continue }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var readBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        while running {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 {
                break
            }
            readBuffer.append(contentsOf: chunk[0..<n])

            while let nlRange = readBuffer.firstRange(of: Data([0x0A])) {
                let lineData = readBuffer.subdata(in: 0..<nlRange.lowerBound)
                readBuffer.removeSubrange(0..<nlRange.upperBound)
                if lineData.isEmpty { continue }

                let response: RPCResponse
                do {
                    let req = try decoder.decode(RPCRequest.self, from: lineData)
                    response = handler(req)
                } catch {
                    response = RPCResponse.failure(id: nil, code: "bad_request", message: "Invalid JSON-RPC request: \(error.localizedDescription)")
                }

                if var outData = try? encoder.encode(response) {
                    outData.append(0x0A)
                    writeAll(fd: fd, data: outData)
                }
            }
        }
    }

    private func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = send(fd, base.advanced(by: offset), data.count - offset, 0)
                if written <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += written
            }
        }
    }
}
