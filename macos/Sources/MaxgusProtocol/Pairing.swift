import Foundation

/// Pairing bootstrap messages exchanged over ALPN `maxgus-mirror-pair/1`.
public enum PairMessage: Sendable, Equatable {
    case pairRequest(PairRequest)
    case pairResponse(PairResponse)
    case pairError(ErrorPayload)
}

public struct PairRequest: Sendable, Equatable {
    public var token: String
    public var clientName: String
    public var csrDER: Data

    public init(token: String, clientName: String, csrDER: Data) {
        self.token = token
        self.clientName = clientName
        self.csrDER = csrDER
    }
}

public struct PairResponse: Sendable, Equatable {
    public var caCertDER: Data
    public var clientCertDER: Data
    public var hostname: String
    public var daemonVersion: String

    public init(caCertDER: Data, clientCertDER: Data, hostname: String, daemonVersion: String) {
        self.caCertDER = caCertDER
        self.clientCertDER = clientCertDER
        self.hostname = hostname
        self.daemonVersion = daemonVersion
    }
}

public enum PairingCodec {
    public static func encodeFrame(_ message: PairMessage) throws -> Data {
        let payload = CBORCodec.encode(encodeMessage(message))
        guard payload.count <= ProtocolConstants.maxFrameSize else {
            throw ControlPlaneError.frameTooLarge(payload.count)
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = Data(capacity: ProtocolConstants.frameHeaderLength + payload.count)
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    public static func decodeFrame(_ data: Data) throws -> PairMessage {
        guard data.count >= ProtocolConstants.frameHeaderLength else {
            throw ControlPlaneError.incompleteFrame(
                expected: ProtocolConstants.frameHeaderLength,
                actual: data.count
            )
        }
        let payloadLen = Int(
            (UInt32(data[data.startIndex]) << 24)
                | (UInt32(data[data.startIndex + 1]) << 16)
                | (UInt32(data[data.startIndex + 2]) << 8)
                | UInt32(data[data.startIndex + 3])
        )
        guard payloadLen <= ProtocolConstants.maxFrameSize else {
            throw ControlPlaneError.frameTooLarge(payloadLen)
        }
        let totalLen = ProtocolConstants.frameHeaderLength + payloadLen
        guard data.count >= totalLen else {
            throw ControlPlaneError.incompleteFrame(expected: totalLen, actual: data.count)
        }
        let payload = data.subdata(in: (data.startIndex + 4)..<(data.startIndex + totalLen))
        do {
            let value = try CBORCodec.decode(payload)
            return try decodeMessage(value)
        } catch let err as CBORError {
            throw ControlPlaneError.cbor(err)
        }
    }

    private static func encodeMessage(_ message: PairMessage) -> CBORValue {
        switch message {
        case .pairRequest(let req):
            return .map([
                (.text("pair_request"), .map([
                    (.text("token"), .text(req.token)),
                    (.text("client_name"), .text(req.clientName)),
                    (.text("csr_der"), .bytes(req.csrDER)),
                ]))
            ])
        case .pairResponse(let res):
            return .map([
                (.text("pair_response"), .map([
                    (.text("ca_cert_der"), .bytes(res.caCertDER)),
                    (.text("client_cert_der"), .bytes(res.clientCertDER)),
                    (.text("hostname"), .text(res.hostname)),
                    (.text("daemon_version"), .text(res.daemonVersion)),
                ]))
            ])
        case .pairError(let err):
            return .map([
                (.text("pair_error"), .map([
                    (.text("code"), .text(err.code)),
                    (.text("message"), .text(err.message)),
                ]))
            ])
        }
    }

    private static func decodeMessage(_ value: CBORValue) throws -> PairMessage {
        guard case .map(let entries) = value, entries.count == 1,
              case .text(let tag) = entries[0].0,
              case .map(let bodyEntries) = entries[0].1 else {
            throw CBORError.typeMismatch(expected: "single-entry tagged pair message")
        }

        var body: [String: CBORValue] = [:]
        for (k, v) in bodyEntries {
            guard case .text(let key) = k else {
                throw CBORError.typeMismatch(expected: "string key")
            }
            body[key] = v
        }

        func reqText(_ key: String) throws -> String {
            guard case .text(let s) = body[key] else { throw CBORError.missingField(key) }
            return s
        }
        func reqBytes(_ key: String) throws -> Data {
            guard case .bytes(let b) = body[key] else { throw CBORError.missingField(key) }
            return b
        }

        switch tag {
        case "pair_request":
            return .pairRequest(PairRequest(
                token: try reqText("token"),
                clientName: try reqText("client_name"),
                csrDER: try reqBytes("csr_der")
            ))
        case "pair_response":
            return .pairResponse(PairResponse(
                caCertDER: try reqBytes("ca_cert_der"),
                clientCertDER: try reqBytes("client_cert_der"),
                hostname: try reqText("hostname"),
                daemonVersion: try reqText("daemon_version")
            ))
        case "pair_error":
            return .pairError(ErrorPayload(
                code: try reqText("code"),
                message: try reqText("message")
            ))
        default:
            throw ControlPlaneError.unknownMessageVariant(tag)
        }
    }
}
