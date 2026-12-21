import CryptoKit
import Foundation
import MaxgusProtocol
import Network
import Security

public enum QUICClientError: Error, Sendable, LocalizedError {
    case connectionFailed(String)
    case pairingFailed(code: String, message: String)
    case protocolMismatch(String)
    case remoteError(code: String, message: String)
    case unexpectedEOF
    case invalidState(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): "QUIC connection failed: \(msg)"
        case .pairingFailed(let code, let msg): "Pairing rejected (\(code)): \(msg)"
        case .protocolMismatch(let msg): "Protocol error: \(msg)"
        case .remoteError(let code, let msg): "Daemon error (\(code)): \(msg)"
        case .unexpectedEOF: "Remote QUIC stream closed unexpectedly"
        case .invalidState(let msg): "Invalid client state: \(msg)"
        }
    }
}

/// Lightweight async serializer ensuring only one caller writes/reads a QUIC stream at a time,
/// with optional high-priority insertion so interactive RPCs (`LaunchApp`, `KillApp`) never wait
/// behind a queue of background icon fetches.
public actor AsyncStreamGate {
    private var locked = false
    private var highPriorityWaiters: [CheckedContinuation<Void, Never>] = []
    private var normalWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire(highPriority: Bool = true) async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { cont in
            if highPriority {
                highPriorityWaiters.append(cont)
            } else {
                normalWaiters.append(cont)
            }
        }
    }

    public func release() {
        if !highPriorityWaiters.isEmpty {
            let next = highPriorityWaiters.removeFirst()
            next.resume()
        } else if !normalWaiters.isEmpty {
            let next = normalWaiters.removeFirst()
            next.resume()
        } else {
            locked = false
        }
    }
}

/// Multiplexed bidirectional QUIC Data Plane stream (Streams 1..N) sharing the
/// parent `QUICControlClient`'s persistent QUIC + TLS 1.3 + mTLS connection.
public final class QUICDataStream: @unchecked Sendable {
    public let sessionID: String
    private let connection: NWConnection
    private let sendGate = AsyncStreamGate()

    internal init(sessionID: String, connection: NWConnection) {
        self.sessionID = sessionID
        self.connection = connection
    }

    deinit {
        connection.cancel()
    }

    public func send(_ message: DataMessage) async throws {
        let frame = try DataPlaneCodec.encodeFrame(message)
        await sendGate.acquire()
        do {
            try await QUICControlClient.sendAll(frame, on: connection)
            await sendGate.release()
        } catch {
            await sendGate.release()
            throw error
        }
    }

    public func receive() async throws -> DataMessage {
        let frame = try await QUICControlClient.readFrameBytes(on: connection)
        return try DataPlaneCodec.decodeFrame(frame)
    }

    public func receiveRawFrame() async throws -> Data {
        try await QUICControlClient.readFrameBytes(on: connection)
    }

    public func close() {
        connection.cancel()
    }
}

/// Dedicated low-latency QUIC input stream sender that isolates interactive mouse/keyboard
/// traffic from bulk video/LZ4 streams and coalesces rapid `PointerMotion` bursts so
/// input never backs up behind stale cursor moves.
public final class QUICInputSender: @unchecked Sendable {
    public let sessionID: String
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var discreteQueue: [DataMessage] = []
    private var latestMotionBySurface: [UInt32: PointerMotion] = [:]
    private var motionOrder: [UInt32] = []
    private var isSending = false
    private var isClosed = false

    internal init(sessionID: String, connection: NWConnection, queue: DispatchQueue) {
        self.sessionID = sessionID
        self.connection = connection
        self.queue = queue
    }

    deinit {
        connection.cancel()
    }

    public func enqueue(_ message: DataMessage) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            if case .pointerMotion(let motion) = message {
                if self.latestMotionBySurface[motion.surfaceID] == nil {
                    self.motionOrder.append(motion.surfaceID)
                }
                // Coalesce: keep only the newest pointer coordinate while in-flight.
                self.latestMotionBySurface[motion.surfaceID] = motion
            } else {
                // Flush any pending pointer motion before clicks/keys so hit-testing uses latest pos.
                if case .pointerButton = message {
                    self.flushPendingMotionsIntoDiscrete()
                }
                self.discreteQueue.append(message)
            }
            self.pumpNext()
        }
    }

    public func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isClosed = true
            self.discreteQueue.removeAll()
            self.latestMotionBySurface.removeAll()
            self.motionOrder.removeAll()
            self.connection.cancel()
        }
    }

    private func flushPendingMotionsIntoDiscrete() {
        for sid in motionOrder {
            if let motion = latestMotionBySurface.removeValue(forKey: sid) {
                discreteQueue.append(.pointerMotion(motion))
            }
        }
        motionOrder.removeAll()
    }

    private func pumpNext() {
        guard !isSending, !isClosed else { return }
        let nextMessage: DataMessage?
        if !discreteQueue.isEmpty {
            nextMessage = discreteQueue.removeFirst()
        } else if !motionOrder.isEmpty {
            let sid = motionOrder.removeFirst()
            if let motion = latestMotionBySurface.removeValue(forKey: sid) {
                nextMessage = .pointerMotion(motion)
            } else {
                nextMessage = nil
            }
        } else {
            nextMessage = nil
        }

        guard let message = nextMessage else { return }
        guard let frame = try? DataPlaneCodec.encodeFrame(message) else {
            pumpNext()
            return
        }

        isSending = true
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isSending = false
            if error != nil {
                self.isClosed = true
                return
            }
            self.pumpNext()
        })
    }
}

/// Dedicated separate QUIC/UDP connection (`maxgus-mirror-audio/1`) streaming low-latency
/// 48 kHz PCM between Linux PipeWire virtual devices and macOS CoreAudio devices.
public final class QUICAudioConnection: @unchecked Sendable {
    public struct Status: Sendable, Equatable, Decodable {
        public let outputSink: String?
        public let inputSource: String?

        enum CodingKeys: String, CodingKey {
            case outputSink = "output_sink"
            case inputSource = "input_source"
        }
    }

    private static let msgConfig: UInt8 = 0x01
    private static let msgOutputPCM: UInt8 = 0x02
    private static let msgInputPCM: UInt8 = 0x03
    private static let msgStatus: UInt8 = 0x04

    public let status: Status
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var isClosed = false
    private var isSending = false
    private var pendingMicChunks: [Data] = []

    internal init(connection: NWConnection, queue: DispatchQueue, status: Status) {
        self.connection = connection
        self.queue = queue
        self.status = status
    }

    deinit {
        connection.cancel()
    }

    public func sendMicPCM(_ pcm: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            // Bound queued mic chunks to 4 (~80 ms) so voice latency never drifts.
            if self.pendingMicChunks.count >= 4 {
                self.pendingMicChunks.removeFirst()
            }
            self.pendingMicChunks.append(pcm)
            self.pumpMic()
        }
    }

    private func pumpMic() {
        guard !isSending, !isClosed, !pendingMicChunks.isEmpty else { return }
        let pcm = pendingMicChunks.removeFirst()
        let packet = Self.encodePacket(kind: Self.msgInputPCM, payload: pcm)
        isSending = true
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isSending = false
            if error != nil {
                self.isClosed = true
                return
            }
            self.pumpMic()
        })
    }

    public func receiveOutputPCM() async throws -> Data {
        while true {
            let (kind, payload) = try await Self.readPacket(on: connection)
            if kind == Self.msgOutputPCM {
                return payload
            }
        }
    }

    public func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isClosed = true
            self.pendingMicChunks.removeAll()
            self.connection.cancel()
        }
    }

    internal static func encodePacket(kind: UInt8, payload: Data) -> Data {
        var packet = Data(capacity: 5 + payload.count)
        packet.append(kind)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }

    internal static func readPacket(on conn: NWConnection) async throws -> (UInt8, Data) {
        let header = try await QUICControlClient.readExact(5, on: conn)
        let kind = header[0]
        let len = Int(
            (UInt32(header[1]) << 24)
                | (UInt32(header[2]) << 16)
                | (UInt32(header[3]) << 8)
                | UInt32(header[4])
        )
        guard len <= 256 * 1024 else {
            throw QUICClientError.protocolMismatch("Audio packet too large: \(len)")
        }
        let body = len > 0 ? try await QUICControlClient.readExact(len, on: conn) : Data()
        return (kind, body)
    }
}

/// Dedicated separate QUIC/UDP connection (`maxgus-mirror-camera/1`) streaming low-latency
/// MJPEG frames from a macOS `AVFoundation` camera into a Linux PipeWire / V4L2 virtual camera.
/// Uses a single-slot coalescer so network jitter drops stale frames rather than queuing lag.
public final class QUICCameraConnection: @unchecked Sendable {
    public struct Status: Sendable, Equatable, Decodable {
        public let active: Bool
        public let backend: String
        public let device: String
        public let message: String
    }

    internal struct ConfigPayload: Encodable {
        let width: Int
        let height: Int
        let fps: Int
        let backend: String
        let v4l2_device: String
    }

    internal static let msgConfig: UInt8 = 0x01
    internal static let msgJPEGFrame: UInt8 = 0x02
    internal static let msgStatus: UInt8 = 0x03

    public let status: Status
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var isClosed = false
    private var isSending = false
    private var latestJPEGFrame: Data?

    internal init(connection: NWConnection, queue: DispatchQueue, status: Status) {
        self.connection = connection
        self.queue = queue
        self.status = status
    }

    deinit {
        connection.cancel()
    }

    public func sendJPEGFrame(_ jpeg: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.latestJPEGFrame = jpeg
            self.pumpFrame()
        }
    }

    private func pumpFrame() {
        guard !isSending, !isClosed, let jpeg = latestJPEGFrame else { return }
        latestJPEGFrame = nil
        let packet = QUICAudioConnection.encodePacket(kind: Self.msgJPEGFrame, payload: jpeg)
        isSending = true
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isSending = false
            if error != nil {
                self.isClosed = true
                return
            }
            self.pumpFrame()
        })
    }

    public func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isClosed = true
            self.latestJPEGFrame = nil
            self.connection.cancel()
        }
    }
}

/// Dedicated separate QUIC/UDP connection (`maxgus-mirror-fs/1`) serving sandboxed
/// local macOS folders to a Linux FUSE3 mount (`~/MacShared`).
public final class QUICFolderShareConnection: @unchecked Sendable {
    public let status: FsMountStatus
    private let connection: NWConnection
    private let provider: LocalFolderShareProvider
    private let sendQueue: DispatchQueue
    private let workerQueue = DispatchQueue(
        label: "com.maxgus.mirror.fs-worker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private var isClosed = false
    private var isSending = false
    private var pendingFrames: [Data] = []
    private var serveTask: Task<Void, Never>?
    private var onDisconnect: (@Sendable (String?) -> Void)?

    internal init(
        connection: NWConnection,
        sendQueue: DispatchQueue,
        provider: LocalFolderShareProvider,
        status: FsMountStatus,
        onDisconnect: (@Sendable (String?) -> Void)? = nil
    ) {
        self.connection = connection
        self.sendQueue = sendQueue
        self.provider = provider
        self.status = status
        self.onDisconnect = onDisconnect
        startServeLoop()
    }

    deinit {
        serveTask?.cancel()
        provider.closeAllHandles()
        connection.cancel()
    }

    private func startServeLoop() {
        serveTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var disconnectError: String?
            do {
                while !Task.isCancelled {
                    let frameBytes = try await QUICControlClient.readFrameBytes(on: self.connection)
                    let envelope = try FsPlaneCodec.decodeRequest(frameBytes)
                    self.workerQueue.async { [weak self] in
                        guard let self else { return }
                        let result = self.provider.handle(envelope.op)
                        let replyEnv = FsResponseEnvelope(reqID: envelope.reqID, result: result)
                        do {
                            let encoded = try FsPlaneCodec.encodeResponse(replyEnv)
                            self.enqueueFrame(encoded)
                        } catch {
                            fputs("[maxgus-fs] encodeResponse error: \(error)\n", stderr)
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    fputs("[maxgus-fs] serveLoop error: \(error)\n", stderr)
                    disconnectError = error.localizedDescription
                }
            }
            self.finish(reason: disconnectError)
        }
    }

    private func enqueueFrame(_ frame: Data) {
        sendQueue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.pendingFrames.append(frame)
            self.pumpSend()
        }
    }

    private func pumpSend() {
        guard !isSending, !isClosed, !pendingFrames.isEmpty else { return }
        let frame = pendingFrames.removeFirst()
        isSending = true
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isSending = false
            if error != nil {
                self.isClosed = true
                self.pendingFrames.removeAll()
                return
            }
            self.pumpSend()
        })
    }

    private func finish(reason: String?) {
        var callback: (@Sendable (String?) -> Void)?
        sendQueue.sync {
            if !self.isClosed {
                self.isClosed = true
                self.pendingFrames.removeAll()
                callback = self.onDisconnect
                self.onDisconnect = nil
            }
        }
        provider.closeAllHandles()
        connection.cancel()
        callback?(reason)
    }

    public func close() {
        serveTask?.cancel()
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.isClosed = true
            self.onDisconnect = nil
            self.pendingFrames.removeAll()
            // Send a clean QUIC stream FIN so Linux unmounts immediately rather than
            // waiting for the QUIC idle timeout.
            self.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                self.connection.cancel()
            })
        }
        provider.closeAllHandles()
    }
}

/// Live `Network.framework` QUIC + TLS 1.3 + mTLS client for Maxgus-mirror.
///
/// Manages up to three independent QUIC/UDP connections to the Linux host:
/// 1. `maxgus-mirror/1`: Control Plane (Stream 0) + per-app Video/LZ4 streams (Streams 1..N)
/// 2. `maxgus-mirror-input/1`: Dedicated Input QUIC/UDP connection (isolated congestion window)
/// 3. `maxgus-mirror-audio/1`: Optional Dedicated Audio QUIC/UDP connection (PipeWire <-> CoreAudio)
public final class QUICControlClient: @unchecked Sendable {
    public static let controlALPN = HostEndpointConfig.alpnProtocol
    public static let inputALPN = HostEndpointConfig.inputALPNProtocol
    public static let audioALPN = HostEndpointConfig.audioALPNProtocol
    public static let cameraALPN = HostEndpointConfig.cameraALPNProtocol
    public static let fsALPN = HostEndpointConfig.fsALPNProtocol
    public static let pairALPN = "maxgus-mirror-pair/1"

    private let queue = DispatchQueue(label: "com.maxgus.mirror.quic-client", qos: .userInitiated)
    private let inputQueue = DispatchQueue(label: "com.maxgus.mirror.quic-input", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.maxgus.mirror.quic-audio", qos: .userInteractive)
    private let cameraQueue = DispatchQueue(label: "com.maxgus.mirror.quic-camera", qos: .userInitiated)
    private let fsQueue = DispatchQueue(label: "com.maxgus.mirror.quic-fs", qos: .userInitiated)
    private let controlGate = AsyncStreamGate()
    private var connectionGroup: NWConnectionGroup?
    private var inputConnectionGroup: NWConnectionGroup?
    private var controlStream: NWConnection?
    private var lastEndpoint: HostEndpointConfig?
    private var lastStore: ClientIdentityStore?
    private var nextRequestID: UInt64 = 1

    public init() {}

    deinit {
        controlStream?.cancel()
        inputConnectionGroup?.cancel()
        connectionGroup?.cancel()
    }

    // MARK: - Pairing Bootstrap

    /// Pairs this Mac with a running Linux `maxgus-mirror-daemon` using a one-time token.
    /// Generates a P-256 private key in the macOS Keychain, sends a PKCS#10 CSR over QUIC TLS 1.3,
    /// verifies the optional server SHA-256 fingerprint, and persists the signed identity + Host CA.
    public static func pair(
        endpoint: HostEndpointConfig,
        token: String,
        clientName: String = Host.current().localizedName ?? "maxgus-macos",
        expectedServerSHA256: String? = nil,
        store: ClientIdentityStore = ClientIdentityStore()
    ) async throws -> PairedHostRecord {
        let privateKey = store.generateClientKey()
        let csrDER = try PKCS10Builder.createP256CSR(commonName: clientName, privateKey: privateKey)

        let quicOptions = NWProtocolQUIC.Options(alpn: [pairALPN])
        quicOptions.direction = .bidirectional
        quicOptions.idleTimeout = 75_000
        quicOptions.initialMaxData = 4 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 1024 * 1024
        quicOptions.initialMaxStreamsBidirectional = 4
        let secOptions = quicOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)

        let normalizedExpected = expectedServerSHA256?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        let verifyQueue = DispatchQueue(label: "com.maxgus.mirror.pair-verify")
        sec_protocol_options_set_verify_block(secOptions, { _, secTrust, completion in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first else {
                completion(false)
                return
            }
            let leafDER = SecCertificateCopyData(leaf) as Data
            let observed = PairedHostRecord.sha256ColonHex(leafDER)
            if let expected = normalizedExpected, !expected.isEmpty {
                completion(observed == expected)
            } else {
                completion(true)
            }
        }, verifyQueue)

        let params = NWParameters(quic: quicOptions)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw QUICClientError.connectionFailed("Invalid port \(endpoint.port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: params)
        defer { conn.cancel() }

        let ioQueue = DispatchQueue(label: "com.maxgus.mirror.pair-io")
        try await waitUntilReady(conn, queue: ioQueue)

        let reqFrame = try PairingCodec.encodeFrame(
            .pairRequest(PairRequest(token: token, clientName: clientName, csrDER: csrDER))
        )
        try await sendAll(reqFrame, on: conn)

        let respFrame = try await readFrameBytes(on: conn)
        let response = try PairingCodec.decodeFrame(respFrame)

        switch response {
        case .pairResponse(let res):
            let record = PairedHostRecord(
                hostAddress: endpoint.host,
                port: endpoint.port,
                remoteHostname: res.hostname,
                caCertDER: res.caCertDER,
                clientCertDER: res.clientCertDER
            )
            try store.savePairedHost(record, privateKey: privateKey)
            return record
        case .pairError(let err):
            throw QUICClientError.pairingFailed(code: err.code, message: err.message)
        case .pairRequest:
            throw QUICClientError.protocolMismatch("Unexpected pair_request from daemon")
        }
    }

    // MARK: - Authenticated mTLS Multiplexed Connection

    /// Opens a single persistent, strictly mTLS-authenticated QUIC TLS 1.3 multiplexed
    /// connection (`NWConnectionGroup`) to a paired Linux host and negotiates `Hello` on Stream 0.
    public func connect(
        endpoint: HostEndpointConfig,
        store: ClientIdentityStore = ClientIdentityStore(),
        clientName: String = Host.current().localizedName ?? "maxgus-macos",
        clientVersion: String = "1.0.0"
    ) async throws -> HelloAck {
        let (record, identity, caCert) = try store.loadCredentials(for: endpoint.host)

        let params = endpoint.makeQUICParameters(
            clientIdentity: identity,
            pinnedCA: caCert,
            expectedServerHostname: record.remoteHostname
        )

        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw QUICClientError.connectionFailed("Invalid port \(endpoint.port)")
        }

        disconnect()

        let nwEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(endpoint.host), port: nwPort)
        let group = NWConnectionGroup(with: NWMultiplexGroup(to: nwEndpoint), using: params)
        group.setReceiveHandler(maximumMessageSize: 65536, rejectOversizedMessages: false) { _, _, _ in }
        group.newConnectionHandler = { incoming in
            incoming.cancel()
        }
        self.connectionGroup = group
        self.lastEndpoint = endpoint
        self.lastStore = store

        try await Self.waitGroupReady(group, queue: queue)

        guard let ctrl = group.extract(connectionTo: nil, using: nil) else {
            throw QUICClientError.connectionFailed("Failed to extract QUIC Stream 0 from multiplex group")
        }
        self.controlStream = ctrl

        try await Self.waitUntilReady(ctrl, queue: queue, label: "control-stream")

        let reply = try await sendRequest(
            .hello(Hello(
                clientName: clientName,
                clientVersion: clientVersion,
                capabilities: [
                    "discovery", "icons", "heartbeat", "wl_shm_lz4",
                    "video_h264", "video_hevc",
                    "dedicated_input_connection", "audio_pipewire",
                ]
            ))
        )
        guard case .helloAck(let ack) = reply else {
            throw QUICClientError.protocolMismatch("Expected hello_ack, got \(reply)")
        }

        // Open a completely separate QUIC/UDP connection (`maxgus-mirror-input/1`) dedicated
        // solely to mouse/keyboard input so it gets its own UDP socket & congestion window.
        if ack.capabilities.contains("dedicated_input_connection") {
            let inputParams = endpoint.makeQUICParameters(
                clientIdentity: identity,
                pinnedCA: caCert,
                expectedServerHostname: record.remoteHostname,
                isMultiplexGroup: true,
                alpn: Self.inputALPN,
                serviceClass: .interactiveVoice
            )
            let inputGroup = NWConnectionGroup(with: NWMultiplexGroup(to: nwEndpoint), using: inputParams)
            inputGroup.setReceiveHandler(maximumMessageSize: 65536, rejectOversizedMessages: false) { _, _, _ in }
            inputGroup.newConnectionHandler = { incoming in incoming.cancel() }
            if (try? await Self.waitGroupReady(inputGroup, queue: inputQueue, timeoutSeconds: 4.0)) != nil {
                self.inputConnectionGroup = inputGroup
            } else {
                inputGroup.cancel()
            }
        }

        return ack
    }

    public func disconnect() {
        controlStream?.cancel()
        controlStream = nil
        inputConnectionGroup?.cancel()
        inputConnectionGroup = nil
        connectionGroup?.cancel()
        connectionGroup = nil
    }

    /// True if a completely separate QUIC/UDP connection (`maxgus-mirror-input/1`) is active.
    public var hasDedicatedInputConnection: Bool {
        inputConnectionGroup != nil
    }

    /// Opens a completely separate QUIC/UDP connection (`maxgus-mirror-audio/1`) for
    /// bidirectional 48 kHz PipeWire <-> macOS CoreAudio forwarding.
    public func openAudioConnection(
        enableOutput: Bool,
        enableInput: Bool
    ) async throws -> QUICAudioConnection {
        guard let endpoint = lastEndpoint, let store = lastStore else {
            throw QUICClientError.invalidState("Not connected")
        }
        guard enableOutput || enableInput else {
            throw QUICClientError.invalidState("Neither audio output nor input is enabled")
        }
        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw QUICClientError.connectionFailed("Invalid port \(endpoint.port)")
        }
        let (record, identity, caCert) = try store.loadCredentials(for: endpoint.host)
        let audioParams = endpoint.makeQUICParameters(
            clientIdentity: identity,
            pinnedCA: caCert,
            expectedServerHostname: record.remoteHostname,
            isMultiplexGroup: false,
            alpn: Self.audioALPN,
            serviceClass: .interactiveVoice
        )
        let conn = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: audioParams)
        try await Self.waitUntilReady(conn, queue: audioQueue, timeoutSeconds: 6.0, label: "audio-conn")

        var flags: UInt8 = 0
        if enableOutput { flags |= 0x01 }
        if enableInput { flags |= 0x02 }
        let configPacket = QUICAudioConnection.encodePacket(kind: 0x01, payload: Data([flags]))
        try await Self.sendAll(configPacket, on: conn)

        let (kind, body) = try await QUICAudioConnection.readPacket(on: conn)
        guard kind == 0x04 else {
            conn.cancel()
            throw QUICClientError.protocolMismatch("Expected audio status (0x04), got \(kind)")
        }
        let status = (try? JSONDecoder().decode(QUICAudioConnection.Status.self, from: body))
            ?? QUICAudioConnection.Status(outputSink: nil, inputSource: nil)
        return QUICAudioConnection(connection: conn, queue: audioQueue, status: status)
    }

    /// Opens a completely separate QUIC/UDP connection (`maxgus-mirror-camera/1`) for
    /// streaming macOS `AVFoundation` camera frames into Linux PipeWire (`Video/Source`, default)
    /// and/or `v4l2loopback` (`/dev/video*`).
    public func openCameraConnection(
        width: Int = 1280,
        height: Int = 720,
        fps: Int = 30,
        backend: String = "pipewire",
        v4l2Device: String = ""
    ) async throws -> QUICCameraConnection {
        guard let endpoint = lastEndpoint, let store = lastStore else {
            throw QUICClientError.invalidState("Not connected")
        }
        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw QUICClientError.connectionFailed("Invalid port \(endpoint.port)")
        }
        let (record, identity, caCert) = try store.loadCredentials(for: endpoint.host)
        let cameraParams = endpoint.makeQUICParameters(
            clientIdentity: identity,
            pinnedCA: caCert,
            expectedServerHostname: record.remoteHostname,
            isMultiplexGroup: false,
            alpn: Self.cameraALPN,
            serviceClass: .interactiveVideo
        )
        let conn = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: cameraParams)
        try await Self.waitUntilReady(conn, queue: cameraQueue, timeoutSeconds: 6.0, label: "camera-conn")

        let cfg = QUICCameraConnection.ConfigPayload(
            width: width,
            height: height,
            fps: fps,
            backend: backend,
            v4l2_device: v4l2Device
        )
        let cfgJSON = try JSONEncoder().encode(cfg)
        let configPacket = QUICAudioConnection.encodePacket(kind: QUICCameraConnection.msgConfig, payload: cfgJSON)
        try await Self.sendAll(configPacket, on: conn)

        let (kind, body) = try await QUICAudioConnection.readPacket(on: conn)
        guard kind == QUICCameraConnection.msgStatus else {
            conn.cancel()
            throw QUICClientError.protocolMismatch("Expected camera status (0x03), got \(kind)")
        }
        let status = (try? JSONDecoder().decode(QUICCameraConnection.Status.self, from: body))
            ?? QUICCameraConnection.Status(active: false, backend: backend, device: "", message: "Invalid camera status")
        guard status.active else {
            conn.cancel()
            throw QUICClientError.remoteError(code: "camera_unavailable", message: status.message)
        }
        return QUICCameraConnection(connection: conn, queue: cameraQueue, status: status)
    }

    /// Opens a completely separate QUIC/UDP connection (`maxgus-mirror-fs/1`) that mounts
    /// selected local macOS folders on the Linux host via unprivileged FUSE3 (`~/MacShared`).
    public func openFolderShareConnection(
        folders: [LocalSharedFolder],
        mountPoint: String = "",
        onDisconnect: (@Sendable (String?) -> Void)? = nil
    ) async throws -> QUICFolderShareConnection {
        guard let endpoint = lastEndpoint, let store = lastStore else {
            throw QUICClientError.invalidState("Not connected")
        }
        guard !folders.isEmpty else {
            throw QUICClientError.invalidState("No local folders selected to share")
        }
        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw QUICClientError.connectionFailed("Invalid port \(endpoint.port)")
        }
        let (record, identity, caCert) = try store.loadCredentials(for: endpoint.host)
        let fsParams = endpoint.makeQUICParameters(
            clientIdentity: identity,
            pinnedCA: caCert,
            expectedServerHostname: record.remoteHostname,
            isMultiplexGroup: false,
            alpn: Self.fsALPN,
            serviceClass: .responsiveData
        )
        let conn = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: fsParams)
        try await Self.waitUntilReady(conn, queue: fsQueue, timeoutSeconds: 8.0, label: "fs-conn")

        let cfg = FsMountConfig(
            mountPoint: mountPoint,
            shares: folders.map { FsShareSpec(name: $0.name, readOnly: $0.readOnly) }
        )
        let cfgFrame = try FsPlaneCodec.encodeMountConfig(cfg)
        try await Self.sendAll(cfgFrame, on: conn)

        let statusBytes = try await Self.readFrameBytes(on: conn)
        let status = try FsPlaneCodec.decodeMountStatus(statusBytes)
        guard status.active else {
            conn.cancel()
            throw QUICClientError.remoteError(code: "fs_mount_failed", message: status.message)
        }

        let provider = LocalFolderShareProvider(folders: folders)
        return QUICFolderShareConnection(
            connection: conn,
            sendQueue: fsQueue,
            provider: provider,
            status: status,
            onDisconnect: onDisconnect
        )
    }

    /// Opens a new independent bidirectional QUIC stream on the existing mTLS connection
    /// and attaches it to `sessionID` returned by `launchApp(...)`.
    public func openDataStream(sessionID: String) async throws -> QUICDataStream {
        guard let group = connectionGroup else {
            throw QUICClientError.invalidState("Not connected")
        }
        guard let streamConn = group.extract(connectionTo: nil, using: nil) else {
            throw QUICClientError.connectionFailed("Failed to extract multiplexed QUIC Data Plane stream")
        }

        try await Self.waitUntilReady(streamConn, queue: queue, label: "data-stream")

        let stream = QUICDataStream(sessionID: sessionID, connection: streamConn)
        try await stream.send(.attachSession(AttachSession(sessionID: sessionID)))

        let reply = try await stream.receive()
        switch reply {
        case .sessionReady:
            return stream
        case .dataError(let err):
            stream.close()
            throw QUICClientError.remoteError(code: err.code, message: err.message)
        default:
            stream.close()
            throw QUICClientError.protocolMismatch("Expected session_ready, got \(reply)")
        }
    }

    /// Opens a dedicated, high-priority bidirectional QUIC input stream — preferring the
    /// completely separate `maxgus-mirror-input/1` QUIC/UDP connection (isolated UDP socket &
    /// congestion window from bulk video) and falling back to a separate stream on the main group.
    public func openInputStream(sessionID: String) async throws -> QUICInputSender {
        guard let group = inputConnectionGroup ?? connectionGroup else {
            throw QUICClientError.invalidState("Not connected")
        }
        guard let streamConn = group.extract(connectionTo: nil, using: nil) else {
            throw QUICClientError.connectionFailed("Failed to extract dedicated QUIC input stream")
        }

        try await Self.waitUntilReady(streamConn, queue: inputQueue, label: "input-stream")

        let attachFrame = try DataPlaneCodec.encodeFrame(.attachInput(AttachSession(sessionID: sessionID)))
        try await Self.sendAll(attachFrame, on: streamConn)

        let replyBytes = try await Self.readFrameBytes(on: streamConn)
        let reply = try DataPlaneCodec.decodeFrame(replyBytes)
        switch reply {
        case .sessionReady:
            return QUICInputSender(sessionID: sessionID, connection: streamConn, queue: inputQueue)
        case .dataError(let err):
            streamConn.cancel()
            throw QUICClientError.remoteError(code: err.code, message: err.message)
        default:
            streamConn.cancel()
            throw QUICClientError.protocolMismatch("Expected session_ready on input stream, got \(reply)")
        }
    }

    // MARK: - Control Plane RPCs (Stream 0)

    public func heartbeat() async throws -> UInt64 {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let reply = try await sendRequest(.heartbeat(Heartbeat(timestampMs: nowMs)))
        guard case .heartbeatAck(let ack) = reply else {
            throw QUICClientError.protocolMismatch("Expected heartbeat_ack, got \(reply)")
        }
        return UInt64(Date().timeIntervalSince1970 * 1000) &- ack.timestampMs
    }

    public func listApps(includeHidden: Bool = false) async throws -> [AppEntry] {
        let reply = try await sendRequest(.listApps(ListApps(includeHidden: includeHidden)))
        guard case .appCatalog(let catalog) = reply else {
            throw QUICClientError.protocolMismatch("Expected app_catalog, got \(reply)")
        }
        return catalog.apps
    }

    public func getAppIcon(appID: String, preferredSize: UInt32 = 64) async throws -> AppIcon {
        let reply = try await sendRequest(
            .getAppIcon(GetAppIcon(appID: appID, preferredSize: preferredSize)),
            highPriority: false
        )
        guard case .appIcon(let icon) = reply else {
            throw QUICClientError.protocolMismatch("Expected app_icon, got \(reply)")
        }
        return icon
    }

    public func launchApp(
        appID: String,
        args: [String] = [],
        scaleFactor: UInt32 = 240
    ) async throws -> LaunchAppResponse {
        let reply = try await sendRequest(.launchApp(LaunchApp(
            appID: appID,
            args: args,
            scaleFactor: scaleFactor
        )))
        guard case .launchAppResponse(let res) = reply else {
            throw QUICClientError.protocolMismatch("Expected launch_app_response, got \(reply)")
        }
        return res
    }

    public func killApp(sessionID: String) async throws -> Bool {
        let reply = try await sendRequest(.killApp(KillApp(sessionID: sessionID)))
        guard case .killAppResponse(let res) = reply else {
            throw QUICClientError.protocolMismatch("Expected kill_app_response, got \(reply)")
        }
        return res.terminated
    }

    public func sendClipboardUpdate(mimeType: String, data: Data) async throws {
        _ = try await sendRequest(
            .clipboardUpdate(ClipboardUpdate(mimeType: mimeType, data: data)),
            highPriority: false
        )
    }

    public func sendRequest(
        _ message: ControlMessage,
        highPriority: Bool = true
    ) async throws -> ControlMessage {
        await controlGate.acquire(highPriority: highPriority)
        do {
            guard let conn = controlStream else {
                throw QUICClientError.invalidState("Not connected")
            }
            let reqID = nextRequestID
            nextRequestID += 1

            let frame = try ControlPlaneCodec.encodeFrame(ControlEnvelope(requestID: reqID, message: message))
            try await Self.sendAll(frame, on: conn)

            let responseBytes = try await Self.readFrameBytes(on: conn)
            let envelope = try ControlPlaneCodec.decodeFrame(responseBytes)
            guard envelope.requestID == reqID else {
                throw QUICClientError.protocolMismatch(
                    "Control stream request ID mismatch: expected \(reqID), got \(envelope.requestID)"
                )
            }
            if case .error(let err) = envelope.message {
                throw QUICClientError.remoteError(code: err.code, message: err.message)
            }
            await controlGate.release()
            return envelope.message
        } catch {
            await controlGate.release()
            throw error
        }
    }

    // MARK: - Low-level NWConnection / NWConnectionGroup async helpers

    private final class WaitState: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var waitingReason: String?

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }

        func setWaitingReason(_ reason: String) {
            lock.lock()
            waitingReason = reason
            lock.unlock()
        }

        func getWaitingReason() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return waitingReason
        }
    }

    private static func waitGroupReady(
        _ group: NWConnectionGroup,
        queue: DispatchQueue,
        timeoutSeconds: Double = 10.0
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let state = WaitState()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if state.claim() {
                    group.cancel()
                    let detail = state.getWaitingReason() ?? "group timed out after \(Int(timeoutSeconds))s (state=\(group.state))"
                    cont.resume(throwing: QUICClientError.connectionFailed(detail))
                }
            }
            timer.resume()

            group.stateUpdateHandler = { nwState in
                switch nwState {
                case .ready:
                    timer.cancel()
                    if state.claim() { cont.resume() }
                case .failed(let err):
                    timer.cancel()
                    if state.claim() { cont.resume(throwing: QUICClientError.connectionFailed(err.localizedDescription)) }
                case .waiting(let err):
                    state.setWaitingReason("waiting: \(err)")
                    if case .tls = err {
                        timer.cancel()
                        if state.claim() {
                            cont.resume(throwing: QUICClientError.connectionFailed(err.localizedDescription))
                        }
                    }
                case .cancelled:
                    timer.cancel()
                    if state.claim() { cont.resume(throwing: QUICClientError.connectionFailed("Connection group cancelled")) }
                default:
                    state.setWaitingReason("group state: \(nwState)")
                }
            }
            group.start(queue: queue)
        }
    }

    private static func waitUntilReady(
        _ conn: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: Double = 10.0,
        label: String = "connection"
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let state = WaitState()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if state.claim() {
                    conn.cancel()
                    let detail = state.getWaitingReason() ?? "\(label) timed out after \(Int(timeoutSeconds))s (state=\(conn.state))"
                    cont.resume(throwing: QUICClientError.connectionFailed(detail))
                }
            }
            timer.resume()

            conn.stateUpdateHandler = { nwState in
                switch nwState {
                case .ready:
                    timer.cancel()
                    if state.claim() { cont.resume() }
                case .failed(let err):
                    timer.cancel()
                    if state.claim() { cont.resume(throwing: QUICClientError.connectionFailed(err.localizedDescription)) }
                case .waiting(let err):
                    state.setWaitingReason("waiting: \(err)")
                    if case .tls = err {
                        timer.cancel()
                        if state.claim() {
                            cont.resume(throwing: QUICClientError.connectionFailed(err.localizedDescription))
                        }
                    }
                case .cancelled:
                    timer.cancel()
                    if state.claim() { cont.resume(throwing: QUICClientError.connectionFailed("Connection cancelled")) }
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    internal static func sendAll(_ data: Data, on conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: QUICClientError.connectionFailed(error.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    internal static func readExact(_ length: Int, on conn: NWConnection) async throws -> Data {
        if length == 0 { return Data() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: QUICClientError.connectionFailed(error.localizedDescription))
                } else if let data, data.count == length {
                    cont.resume(returning: data)
                } else if isComplete || data == nil {
                    cont.resume(throwing: QUICClientError.unexpectedEOF)
                } else {
                    cont.resume(throwing: QUICClientError.unexpectedEOF)
                }
            }
        }
    }

    internal static func readFrameBytes(on conn: NWConnection) async throws -> Data {
        let header = try await readExact(ProtocolConstants.frameHeaderLength, on: conn)
        let payloadLen = Int(
            (UInt32(header[0]) << 24)
                | (UInt32(header[1]) << 16)
                | (UInt32(header[2]) << 8)
                | UInt32(header[3])
        )
        guard payloadLen <= ProtocolConstants.maxFrameSize else {
            throw ControlPlaneError.frameTooLarge(payloadLen)
        }
        let body = try await readExact(payloadLen, on: conn)
        var frame = Data(capacity: ProtocolConstants.frameHeaderLength + payloadLen)
        frame.append(header)
        frame.append(body)
        return frame
    }
}
