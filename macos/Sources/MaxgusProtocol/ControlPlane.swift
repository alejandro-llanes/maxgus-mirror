import Foundation

public enum ProtocolConstants {
    public static let version: UInt32 = 1
    public static let maxFrameSize: Int = 64 * 1024 * 1024
    public static let frameHeaderLength: Int = 4
}

public enum ControlPlaneError: Error, Sendable, Equatable {
    case frameTooLarge(Int)
    case incompleteFrame(expected: Int, actual: Int)
    case cbor(CBORError)
    case unknownMessageVariant(String)
}

public struct ControlEnvelope: Sendable, Equatable {
    public var version: UInt32
    public var requestID: UInt64
    public var message: ControlMessage

    public init(version: UInt32 = ProtocolConstants.version, requestID: UInt64, message: ControlMessage) {
        self.version = version
        self.requestID = requestID
        self.message = message
    }
}

public enum ControlMessage: Sendable, Equatable {
    case hello(Hello)
    case helloAck(HelloAck)
    case heartbeat(Heartbeat)
    case heartbeatAck(HeartbeatAck)
    case listApps(ListApps)
    case appCatalog(AppCatalog)
    case getAppIcon(GetAppIcon)
    case appIcon(AppIcon)
    case launchApp(LaunchApp)
    case launchAppResponse(LaunchAppResponse)
    case killApp(KillApp)
    case killAppResponse(KillAppResponse)
    case clipboardUpdate(ClipboardUpdate)
    case error(ErrorPayload)
}

public struct Hello: Sendable, Equatable {
    public var clientName: String
    public var clientVersion: String
    public var capabilities: [String]

    public init(clientName: String, clientVersion: String, capabilities: [String]) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.capabilities = capabilities
    }
}

public struct HelloAck: Sendable, Equatable {
    public var daemonVersion: String
    public var hostname: String
    public var capabilities: [String]

    public init(daemonVersion: String, hostname: String, capabilities: [String]) {
        self.daemonVersion = daemonVersion
        self.hostname = hostname
        self.capabilities = capabilities
    }
}

public struct Heartbeat: Sendable, Equatable {
    public var timestampMs: UInt64

    public init(timestampMs: UInt64) {
        self.timestampMs = timestampMs
    }
}

public struct HeartbeatAck: Sendable, Equatable {
    public var timestampMs: UInt64

    public init(timestampMs: UInt64) {
        self.timestampMs = timestampMs
    }
}

public struct ListApps: Sendable, Equatable {
    public var includeHidden: Bool

    public init(includeHidden: Bool = false) {
        self.includeHidden = includeHidden
    }
}

public struct AppEntry: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var comment: String?
    public var categories: [String]
    public var iconName: String?
    public var terminal: Bool

    public init(
        id: String,
        name: String,
        comment: String? = nil,
        categories: [String] = [],
        iconName: String? = nil,
        terminal: Bool = false
    ) {
        self.id = id
        self.name = name
        self.comment = comment
        self.categories = categories
        self.iconName = iconName
        self.terminal = terminal
    }
}

public struct AppCatalog: Sendable, Equatable {
    public var apps: [AppEntry]

    public init(apps: [AppEntry]) {
        self.apps = apps
    }
}

public struct GetAppIcon: Sendable, Equatable {
    public var appID: String
    public var preferredSize: UInt32

    public init(appID: String, preferredSize: UInt32) {
        self.appID = appID
        self.preferredSize = preferredSize
    }
}

public struct AppIcon: Sendable, Equatable {
    public var appID: String
    public var mimeType: String
    public var data: Data

    public init(appID: String, mimeType: String, data: Data) {
        self.appID = appID
        self.mimeType = mimeType
        self.data = data
    }
}

public struct LaunchApp: Sendable, Equatable {
    public var appID: String
    public var args: [String]
    /// Fixed-point 1/120 scale (e.g. 240 = 2.0x Retina).
    public var scaleFactor: UInt32

    public init(appID: String, args: [String] = [], scaleFactor: UInt32 = 240) {
        self.appID = appID
        self.args = args
        self.scaleFactor = scaleFactor
    }
}

public struct LaunchAppResponse: Sendable, Equatable {
    public var sessionID: String
    public var streamID: UInt64
    public var waylandDisplay: String

    public init(sessionID: String, streamID: UInt64, waylandDisplay: String) {
        self.sessionID = sessionID
        self.streamID = streamID
        self.waylandDisplay = waylandDisplay
    }
}

public struct KillApp: Sendable, Equatable {
    public var sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

public struct KillAppResponse: Sendable, Equatable {
    public var sessionID: String
    public var terminated: Bool

    public init(sessionID: String, terminated: Bool) {
        self.sessionID = sessionID
        self.terminated = terminated
    }
}

public struct ClipboardUpdate: Sendable, Equatable {
    public var mimeType: String
    public var data: Data

    public init(mimeType: String, data: Data) {
        self.mimeType = mimeType
        self.data = data
    }
}

public struct ErrorPayload: Sendable, Equatable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// Encodes and decodes length-prefixed CBOR Control Plane frames conforming to
/// `protocol/control-plane.cddl`.
public enum ControlPlaneCodec {
    public static func encodeFrame(_ envelope: ControlEnvelope) throws -> Data {
        let payload = CBORCodec.encode(encodeEnvelope(envelope))
        guard payload.count <= ProtocolConstants.maxFrameSize else {
            throw ControlPlaneError.frameTooLarge(payload.count)
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = Data(capacity: ProtocolConstants.frameHeaderLength + payload.count)
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    public static func decodeFrame(_ data: Data) throws -> ControlEnvelope {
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
            return try decodeEnvelope(value)
        } catch let err as CBORError {
            throw ControlPlaneError.cbor(err)
        }
    }

    // MARK: - CBOR Mapping

    private static func encodeEnvelope(_ env: ControlEnvelope) -> CBORValue {
        .map([
            (.text("version"), .unsigned(UInt64(env.version))),
            (.text("request_id"), .unsigned(env.requestID)),
            (.text("message"), encodeMessage(env.message)),
        ])
    }

    private static func encodeMessage(_ msg: ControlMessage) -> CBORValue {
        switch msg {
        case .hello(let v):
            return .map([
                (.text("hello"), .map([
                    (.text("client_name"), .text(v.clientName)),
                    (.text("client_version"), .text(v.clientVersion)),
                    (.text("capabilities"), .array(v.capabilities.map { .text($0) })),
                ]))
            ])
        case .helloAck(let v):
            return .map([
                (.text("hello_ack"), .map([
                    (.text("daemon_version"), .text(v.daemonVersion)),
                    (.text("hostname"), .text(v.hostname)),
                    (.text("capabilities"), .array(v.capabilities.map { .text($0) })),
                ]))
            ])
        case .heartbeat(let v):
            return .map([
                (.text("heartbeat"), .map([
                    (.text("timestamp_ms"), .unsigned(v.timestampMs))
                ]))
            ])
        case .heartbeatAck(let v):
            return .map([
                (.text("heartbeat_ack"), .map([
                    (.text("timestamp_ms"), .unsigned(v.timestampMs))
                ]))
            ])
        case .listApps(let v):
            return .map([
                (.text("list_apps"), .map([
                    (.text("include_hidden"), .bool(v.includeHidden))
                ]))
            ])
        case .appCatalog(let v):
            return .map([
                (.text("app_catalog"), .map([
                    (.text("apps"), .array(v.apps.map(encodeAppEntry)))
                ]))
            ])
        case .getAppIcon(let v):
            return .map([
                (.text("get_app_icon"), .map([
                    (.text("app_id"), .text(v.appID)),
                    (.text("preferred_size"), .unsigned(UInt64(v.preferredSize))),
                ]))
            ])
        case .appIcon(let v):
            return .map([
                (.text("app_icon"), .map([
                    (.text("app_id"), .text(v.appID)),
                    (.text("mime_type"), .text(v.mimeType)),
                    (.text("data"), .bytes(v.data)),
                ]))
            ])
        case .launchApp(let v):
            return .map([
                (.text("launch_app"), .map([
                    (.text("app_id"), .text(v.appID)),
                    (.text("args"), .array(v.args.map { .text($0) })),
                    (.text("scale_factor"), .unsigned(UInt64(v.scaleFactor))),
                ]))
            ])
        case .launchAppResponse(let v):
            return .map([
                (.text("launch_app_response"), .map([
                    (.text("session_id"), .text(v.sessionID)),
                    (.text("stream_id"), .unsigned(v.streamID)),
                    (.text("wayland_display"), .text(v.waylandDisplay)),
                ]))
            ])
        case .killApp(let v):
            return .map([
                (.text("kill_app"), .map([
                    (.text("session_id"), .text(v.sessionID))
                ]))
            ])
        case .killAppResponse(let v):
            return .map([
                (.text("kill_app_response"), .map([
                    (.text("session_id"), .text(v.sessionID)),
                    (.text("terminated"), .bool(v.terminated)),
                ]))
            ])
        case .clipboardUpdate(let v):
            return .map([
                (.text("clipboard_update"), .map([
                    (.text("mime_type"), .text(v.mimeType)),
                    (.text("data"), .bytes(v.data)),
                ]))
            ])
        case .error(let v):
            return .map([
                (.text("error"), .map([
                    (.text("code"), .text(v.code)),
                    (.text("message"), .text(v.message)),
                ]))
            ])
        }
    }

    private static func encodeAppEntry(_ entry: AppEntry) -> CBORValue {
        .map([
            (.text("id"), .text(entry.id)),
            (.text("name"), .text(entry.name)),
            (.text("comment"), entry.comment.map { .text($0) } ?? .null),
            (.text("categories"), .array(entry.categories.map { .text($0) })),
            (.text("icon_name"), entry.iconName.map { .text($0) } ?? .null),
            (.text("terminal"), .bool(entry.terminal)),
        ])
    }

    private static func decodeEnvelope(_ value: CBORValue) throws -> ControlEnvelope {
        let map = try asStringMap(value)
        let version = UInt32(try requireUInt(map, "version"))
        let requestID = try requireUInt(map, "request_id")
        guard let msgVal = map["message"] else {
            throw CBORError.missingField("message")
        }
        return ControlEnvelope(version: version, requestID: requestID, message: try decodeMessage(msgVal))
    }

    private static func decodeMessage(_ value: CBORValue) throws -> ControlMessage {
        let map = try asStringMap(value)
        guard map.count == 1, let (tag, payloadVal) = map.first else {
            throw CBORError.typeMismatch(expected: "single-entry tagged message map")
        }
        let body = try asStringMap(payloadVal)
        switch tag {
        case "hello":
            return .hello(Hello(
                clientName: try requireString(body, "client_name"),
                clientVersion: try requireString(body, "client_version"),
                capabilities: try requireStringArray(body, "capabilities")
            ))
        case "hello_ack":
            return .helloAck(HelloAck(
                daemonVersion: try requireString(body, "daemon_version"),
                hostname: try requireString(body, "hostname"),
                capabilities: try requireStringArray(body, "capabilities")
            ))
        case "heartbeat":
            return .heartbeat(Heartbeat(timestampMs: try requireUInt(body, "timestamp_ms")))
        case "heartbeat_ack":
            return .heartbeatAck(HeartbeatAck(timestampMs: try requireUInt(body, "timestamp_ms")))
        case "list_apps":
            return .listApps(ListApps(includeHidden: try requireBool(body, "include_hidden")))
        case "app_catalog":
            guard case .array(let items) = body["apps"] else {
                throw CBORError.missingField("apps")
            }
            return .appCatalog(AppCatalog(apps: try items.map(decodeAppEntry)))
        case "get_app_icon":
            return .getAppIcon(GetAppIcon(
                appID: try requireString(body, "app_id"),
                preferredSize: UInt32(try requireUInt(body, "preferred_size"))
            ))
        case "app_icon":
            return .appIcon(AppIcon(
                appID: try requireString(body, "app_id"),
                mimeType: try requireString(body, "mime_type"),
                data: try requireBytes(body, "data")
            ))
        case "launch_app":
            return .launchApp(LaunchApp(
                appID: try requireString(body, "app_id"),
                args: try requireStringArray(body, "args"),
                scaleFactor: UInt32(try requireUInt(body, "scale_factor"))
            ))
        case "launch_app_response":
            return .launchAppResponse(LaunchAppResponse(
                sessionID: try requireString(body, "session_id"),
                streamID: try requireUInt(body, "stream_id"),
                waylandDisplay: try requireString(body, "wayland_display")
            ))
        case "kill_app":
            return .killApp(KillApp(sessionID: try requireString(body, "session_id")))
        case "kill_app_response":
            return .killAppResponse(KillAppResponse(
                sessionID: try requireString(body, "session_id"),
                terminated: try requireBool(body, "terminated")
            ))
        case "clipboard_update":
            return .clipboardUpdate(ClipboardUpdate(
                mimeType: try requireString(body, "mime_type"),
                data: try requireBytes(body, "data")
            ))
        case "error":
            return .error(ErrorPayload(
                code: try requireString(body, "code"),
                message: try requireString(body, "message")
            ))
        default:
            throw ControlPlaneError.unknownMessageVariant(tag)
        }
    }

    private static func decodeAppEntry(_ value: CBORValue) throws -> AppEntry {
        let map = try asStringMap(value)
        return AppEntry(
            id: try requireString(map, "id"),
            name: try requireString(map, "name"),
            comment: try optionalString(map, "comment"),
            categories: try requireStringArray(map, "categories"),
            iconName: try optionalString(map, "icon_name"),
            terminal: try requireBool(map, "terminal")
        )
    }

    private static func asStringMap(_ value: CBORValue) throws -> [String: CBORValue] {
        guard case .map(let entries) = value else {
            throw CBORError.typeMismatch(expected: "map")
        }
        var dict: [String: CBORValue] = [:]
        dict.reserveCapacity(entries.count)
        for (k, v) in entries {
            guard case .text(let key) = k else {
                throw CBORError.typeMismatch(expected: "string map key")
            }
            dict[key] = v
        }
        return dict
    }

    private static func requireUInt(_ map: [String: CBORValue], _ key: String) throws -> UInt64 {
        guard let val = map[key] else { throw CBORError.missingField(key) }
        guard case .unsigned(let n) = val else { throw CBORError.typeMismatch(expected: "uint for \(key)") }
        return n
    }

    private static func requireString(_ map: [String: CBORValue], _ key: String) throws -> String {
        guard let val = map[key] else { throw CBORError.missingField(key) }
        guard case .text(let s) = val else { throw CBORError.typeMismatch(expected: "text for \(key)") }
        return s
    }

    private static func optionalString(_ map: [String: CBORValue], _ key: String) throws -> String? {
        guard let val = map[key] else { return nil }
        switch val {
        case .null: return nil
        case .text(let s): return s
        default: throw CBORError.typeMismatch(expected: "text or null for \(key)")
        }
    }

    private static func requireBool(_ map: [String: CBORValue], _ key: String) throws -> Bool {
        guard let val = map[key] else { throw CBORError.missingField(key) }
        guard case .bool(let b) = val else { throw CBORError.typeMismatch(expected: "bool for \(key)") }
        return b
    }

    private static func requireBytes(_ map: [String: CBORValue], _ key: String) throws -> Data {
        guard let val = map[key] else { throw CBORError.missingField(key) }
        guard case .bytes(let b) = val else { throw CBORError.typeMismatch(expected: "bytes for \(key)") }
        return b
    }

    private static func requireStringArray(_ map: [String: CBORValue], _ key: String) throws -> [String] {
        guard let val = map[key] else { throw CBORError.missingField(key) }
        guard case .array(let items) = val else { throw CBORError.typeMismatch(expected: "array for \(key)") }
        return try items.map { item in
            guard case .text(let s) = item else {
                throw CBORError.typeMismatch(expected: "text element in \(key)")
            }
            return s
        }
    }
}
