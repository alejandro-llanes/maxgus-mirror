import Darwin
import Foundation
import MaxgusProtocol

/// Errors thrown by the local Unix domain socket bridge between `MaxgusMirrorApp`
/// and launched `MaxgusAppProxy` runtime bundles.
public enum ProxySocketError: LocalizedError, Sendable {
    case invalidPath(String)
    case syscallFailed(String, Int32)
    case acceptTimeout
    case closed
    case frameTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            "Invalid Unix socket path: \(path)"
        case .syscallFailed(let op, let code):
            "Proxy IPC \(op) failed: \(String(cString: strerror(code))) (\(code))"
        case .acceptTimeout:
            "Timed out waiting for MaxgusAppProxy to attach"
        case .closed:
            "Proxy IPC connection closed"
        case .frameTooLarge(let size):
            "Proxy IPC frame too large (\(size) bytes)"
        }
    }
}

/// Full-duplex framed Unix domain socket (`AF_UNIX`, `SOCK_STREAM`) carrying
/// length-prefixed `DataPlaneCodec` wire frames between `MaxgusMirrorApp` and
/// a `MaxgusAppProxy` process.
///
/// Using a local Unix socket keeps all LAN QUIC/mTLS traffic inside `MaxgusMirrorApp`
/// (which already holds macOS Local Network permission), avoiding per-app macOS Sequoia
/// Local Network Privacy prompts and eliminating duplicate QUIC handshakes.
public final class ProxySocketConnection: @unchecked Sendable {
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32

    public init(fileDescriptor: Int32) {
        self.fd = fileDescriptor
        Self.configureSocket(fileDescriptor)
    }

    deinit {
        close()
    }

    public static func connect(socketPath: String) throws -> ProxySocketConnection {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw ProxySocketError.syscallFailed("socket", errno)
        }
        Self.configureSocket(sock)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !pathBytes.isEmpty, pathBytes.count <= maxLen else {
            Darwin.close(sock)
            throw ProxySocketError.invalidPath(socketPath)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                for (i, b) in pathBytes.enumerated() {
                    dst[i] = b
                }
                dst[pathBytes.count] = 0
            }
        }
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, addrLen)
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(sock)
            throw ProxySocketError.syscallFailed("connect", err)
        }
        return ProxySocketConnection(fileDescriptor: sock)
    }

    private static func configureSocket(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 2 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
    }

    private func currentFD() -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return fd
    }

    public func sendRawFrame(_ frame: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let sock = currentFD()
        guard sock >= 0 else { throw ProxySocketError.closed }
        try frame.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            let total = rawBuf.count
            while written < total {
                let n = Darwin.write(sock, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw ProxySocketError.syscallFailed("write", errno)
                }
            }
        }
    }

    public func sendMessage(_ message: DataMessage) throws {
        let frame = try DataPlaneCodec.encodeFrame(message)
        try sendRawFrame(frame)
    }

    /// Reads one complete length-prefixed wire frame (`[4-byte BE length][CBOR payload]`).
    public func readRawFrame() throws -> Data {
        let header = try readExact(4)
        let payloadLen = Int(
            (UInt32(header[0]) << 24)
                | (UInt32(header[1]) << 16)
                | (UInt32(header[2]) << 8)
                | UInt32(header[3])
        )
        guard payloadLen <= ProtocolConstants.maxFrameSize else {
            throw ProxySocketError.frameTooLarge(payloadLen)
        }
        var frame = Data(capacity: 4 + payloadLen)
        frame.append(header)
        if payloadLen > 0 {
            frame.append(try readExact(payloadLen))
        }
        return frame
    }

    public func readMessage() throws -> DataMessage {
        let frame = try readRawFrame()
        return try DataPlaneCodec.decodeFrame(frame)
    }

    private func readExact(_ count: Int) throws -> Data {
        let sock = currentFD()
        guard sock >= 0 else { throw ProxySocketError.closed }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < count {
                let n = Darwin.read(sock, base.advanced(by: offset), count - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    throw ProxySocketError.closed
                } else if errno == EINTR {
                    continue
                } else {
                    throw ProxySocketError.syscallFailed("read", errno)
                }
            }
        }
        return data
    }

    public func close() {
        stateLock.lock()
        let sock = fd
        fd = -1
        stateLock.unlock()
        if sock >= 0 {
            _ = Darwin.shutdown(sock, SHUT_RDWR)
            _ = Darwin.close(sock)
        }
    }
}

/// One-shot Unix domain socket listener created by `MaxgusMirrorApp` for each launched
/// `MaxgusAppProxy` instance.
public final class ProxySocketServer: @unchecked Sendable {
    public let socketPath: String
    private let lock = NSLock()
    private var listenFD: Int32

    public init(socketPath: String? = nil) throws {
        let path = socketPath ?? "/tmp/mxm-\(UUID().uuidString.prefix(12).lowercased()).sock"
        self.socketPath = path

        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw ProxySocketError.syscallFailed("socket", errno)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !pathBytes.isEmpty, pathBytes.count <= maxLen else {
            Darwin.close(sock)
            throw ProxySocketError.invalidPath(path)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                for (i, b) in pathBytes.enumerated() {
                    dst[i] = b
                }
                dst[pathBytes.count] = 0
            }
        }

        _ = Darwin.unlink(path)
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, addrLen)
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(sock)
            throw ProxySocketError.syscallFailed("bind", err)
        }
        _ = Darwin.chmod(path, 0o600)

        guard Darwin.listen(sock, 2) == 0 else {
            let err = errno
            Darwin.close(sock)
            _ = Darwin.unlink(path)
            throw ProxySocketError.syscallFailed("listen", err)
        }
        self.listenFD = sock
    }

    deinit {
        close()
    }

    /// Waits for `MaxgusAppProxy` to connect within `timeoutSeconds`, then unlinks the
    /// socket file and closes the listener so `/tmp` stays clean.
    public func acceptClient(timeoutSeconds: Double = 10.0) async throws -> ProxySocketConnection {
        try await Task.detached(priority: .userInitiated) { [self] in
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while true {
                let fd = self.currentListenFD()
                guard fd >= 0 else { throw ProxySocketError.closed }

                let remainingMs = Int32(max(10, min(200, deadline.timeIntervalSinceNow * 1000)))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, remainingMs)
                if ready > 0 {
                    let clientFD = Darwin.accept(fd, nil, nil)
                    if clientFD >= 0 {
                        self.close()
                        return ProxySocketConnection(fileDescriptor: clientFD)
                    }
                    if errno == EINTR { continue }
                    throw ProxySocketError.syscallFailed("accept", errno)
                } else if ready < 0 && errno != EINTR {
                    throw ProxySocketError.syscallFailed("poll", errno)
                }

                if Task.isCancelled {
                    self.close()
                    throw CancellationError()
                }
                if Date() >= deadline {
                    self.close()
                    throw ProxySocketError.acceptTimeout
                }
            }
        }.value
    }

    private func currentListenFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return listenFD
    }

    public func close() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
        _ = Darwin.unlink(socketPath)
    }
}
