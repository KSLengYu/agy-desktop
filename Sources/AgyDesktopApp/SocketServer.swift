import Foundation
import Darwin

final class SocketServer {
    private static let maxBufferBytes = 8 * 1024 * 1024
    private static let maxConcurrentConnections = 16

    private let socketPath: String
    private let stateLock = NSLock()
    private var serverFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var activeConnections = 0
    private var acceptQueue = DispatchQueue(label: "dev.agy.desktop.socket.accept", qos: .userInteractive)
    private var clientQueue = DispatchQueue(label: "dev.agy.desktop.socket.clients", qos: .userInitiated, attributes: .concurrent)
    private var running = false
    private let handler: (RPCRequest) -> RPCResponse

    init(socketPath: String, handler: @escaping (RPCRequest) -> RPCResponse) {
        self.socketPath = socketPath
        self.handler = handler
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func currentServerFD() -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return serverFD
    }

    private func acquireConnectionSlot() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeConnections < SocketServer.maxConcurrentConnections else { return false }
        activeConnections += 1
        return true
    }

    private func releaseConnectionSlot() {
        stateLock.lock()
        activeConnections = max(0, activeConnections - 1)
        stateLock.unlock()
    }

    private func configureClientSocket(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var sendTV = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTV, socklen_t(MemoryLayout<timeval>.size))
        var recvTV = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTV, socklen_t(MemoryLayout<timeval>.size))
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

        let lockPath = socketPath + ".lock"
        let acquiredLockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if acquiredLockFD >= 0 {
            if flock(acquiredLockFD, LOCK_EX | LOCK_NB) != 0 {
                close(acquiredLockFD)
                return false
            }
        }
        var keptLock = false
        defer {
            if !keptLock && acquiredLockFD >= 0 {
                flock(acquiredLockFD, LOCK_UN)
                close(acquiredLockFD)
            }
        }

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

        stateLock.lock()
        serverFD = fd
        lockFD = acquiredLockFD
        running = true
        stateLock.unlock()
        keptLock = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
        return true
    }

    func stop() {
        stateLock.lock()
        let wasRunning = running
        let fd = serverFD
        let lfd = lockFD
        running = false
        serverFD = -1
        lockFD = -1
        stateLock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if wasRunning || fd >= 0 {
            unlink(socketPath)
        }
        if lfd >= 0 {
            flock(lfd, LOCK_UN)
            close(lfd)
        }
    }

    private func acceptLoop() {
        while true {
            stateLock.lock()
            let shouldRun = running
            let fd = serverFD
            stateLock.unlock()
            guard shouldRun && fd >= 0 else { break }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if !isRunning() { break }
                if errno == EINTR { continue }
                if errno == EBADF || errno == EINVAL { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }

            configureClientSocket(clientFD)
            guard acquireConnectionSlot() else {
                let busy = Data("{\"id\":null,\"ok\":false,\"error\":{\"code\":\"server_busy\",\"message\":\"Too many concurrent connections\"}}\n".utf8)
                writeAll(fd: clientFD, data: busy)
                close(clientFD)
                continue
            }

            clientQueue.async { [weak self] in
                guard let self else {
                    close(clientFD)
                    return
                }
                defer { self.releaseConnectionSlot() }
                self.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var readBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        while isRunning() {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            if n == 0 {
                break
            }
            if readBuffer.count + n > SocketServer.maxBufferBytes {
                let errLine = Data("{\"id\":null,\"ok\":false,\"error\":{\"code\":\"request_too_large\",\"message\":\"Request exceeds 8MB limit\"}}\n".utf8)
                writeAll(fd: fd, data: errLine)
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
                } else {
                    let fallback = Data("{\"id\":null,\"ok\":false,\"error\":{\"code\":\"internal_error\",\"message\":\"Failed to encode RPC response\"}}\n".utf8)
                    writeAll(fd: fd, data: fallback)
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
