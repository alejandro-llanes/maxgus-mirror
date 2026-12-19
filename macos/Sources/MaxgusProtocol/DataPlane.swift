import Foundation

/// Data Plane messages exchanged over multiplexed QUIC Streams 1..N (one per app session).
/// Conforms to `protocol/data-plane.cddl`.
public enum DataMessage: Sendable, Equatable {
    // Client -> Daemon
    case attachSession(AttachSession)
    case attachInput(AttachSession)
    case configureWindow(ConfigureWindow)
    case closeWindow(CloseWindow)
    case windowFocus(WindowFocus)
    case pointerMotion(PointerMotion)
    case pointerLeave(PointerLeave)
    case pointerButton(PointerButton)
    case pointerAxis(PointerAxis)
    case keyboardKey(KeyboardKey)
    case keyboardModifiers(KeyboardModifiers)
    case setStreamMode(SetStreamMode)
    // Bidirectional
    case clipboardUpdate(DataClipboardUpdate)
    // Daemon -> Client
    case sessionReady(SessionReady)
    case windowOpened(WindowOpened)
    case popupOpened(PopupOpened)
    case windowMetadata(WindowMetadata)
    case windowHints(WindowHints)
    case cursorShape(CursorShape)
    case windowClosed(WindowClosed)
    case frameUpdate(FrameUpdate)
    case videoFrame(VideoFrame)
    case sessionExited(SessionExited)
    case dataError(DataError)
}

public struct AttachSession: Sendable, Equatable {
    public var sessionID: String
    public init(sessionID: String) { self.sessionID = sessionID }
}

public struct ConfigureWindow: Sendable, Equatable {
    public var surfaceID: UInt32
    public var width: UInt32
    public var height: UInt32
    public var scaleFactor: UInt32
    public init(surfaceID: UInt32, width: UInt32, height: UInt32, scaleFactor: UInt32) {
        self.surfaceID = surfaceID
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
    }
}

public struct CloseWindow: Sendable, Equatable {
    public var surfaceID: UInt32
    public init(surfaceID: UInt32) { self.surfaceID = surfaceID }
}

public struct WindowFocus: Sendable, Equatable {
    public var surfaceID: UInt32
    public var focused: Bool
    public init(surfaceID: UInt32, focused: Bool) {
        self.surfaceID = surfaceID
        self.focused = focused
    }
}

public struct PointerMotion: Sendable, Equatable {
    public var surfaceID: UInt32
    public var xFixed: Int32
    public var yFixed: Int32
    public var timeMs: UInt32
    public init(surfaceID: UInt32, xFixed: Int32, yFixed: Int32, timeMs: UInt32) {
        self.surfaceID = surfaceID
        self.xFixed = xFixed
        self.yFixed = yFixed
        self.timeMs = timeMs
    }
}

public struct PointerLeave: Sendable, Equatable {
    public var surfaceID: UInt32
    public init(surfaceID: UInt32) { self.surfaceID = surfaceID }
}

public struct DataClipboardUpdate: Sendable, Equatable {
    public var mimeType: String
    public var data: Data
    public init(mimeType: String, data: Data) {
        self.mimeType = mimeType
        self.data = data
    }
}

public struct WindowHints: Sendable, Equatable {
    public var surfaceID: UInt32
    public var minWidth: UInt32
    public var minHeight: UInt32
    public var maxWidth: UInt32
    public var maxHeight: UInt32
    public init(surfaceID: UInt32, minWidth: UInt32, minHeight: UInt32, maxWidth: UInt32, maxHeight: UInt32) {
        self.surfaceID = surfaceID
        self.minWidth = minWidth
        self.minHeight = minHeight
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
    }
}

public struct PointerButton: Sendable, Equatable {
    public var surfaceID: UInt32
    public var button: UInt32
    public var pressed: Bool
    public var timeMs: UInt32
    public init(surfaceID: UInt32, button: UInt32, pressed: Bool, timeMs: UInt32) {
        self.surfaceID = surfaceID
        self.button = button
        self.pressed = pressed
        self.timeMs = timeMs
    }
}

public struct PointerAxis: Sendable, Equatable {
    public var surfaceID: UInt32
    public var dxFixed: Int32
    public var dyFixed: Int32
    public var timeMs: UInt32
    public init(surfaceID: UInt32, dxFixed: Int32, dyFixed: Int32, timeMs: UInt32) {
        self.surfaceID = surfaceID
        self.dxFixed = dxFixed
        self.dyFixed = dyFixed
        self.timeMs = timeMs
    }
}

public struct KeyboardKey: Sendable, Equatable {
    public var surfaceID: UInt32
    public var keycode: UInt32
    public var pressed: Bool
    public var timeMs: UInt32
    public init(surfaceID: UInt32, keycode: UInt32, pressed: Bool, timeMs: UInt32) {
        self.surfaceID = surfaceID
        self.keycode = keycode
        self.pressed = pressed
        self.timeMs = timeMs
    }
}

public struct KeyboardModifiers: Sendable, Equatable {
    public var surfaceID: UInt32
    public var depressed: UInt32
    public var latched: UInt32
    public var locked: UInt32
    public var group: UInt32
    public init(surfaceID: UInt32, depressed: UInt32, latched: UInt32, locked: UInt32, group: UInt32) {
        self.surfaceID = surfaceID
        self.depressed = depressed
        self.latched = latched
        self.locked = locked
        self.group = group
    }
}

public struct SessionReady: Sendable, Equatable {
    public var sessionID: String
    public init(sessionID: String) { self.sessionID = sessionID }
}

public struct WindowOpened: Sendable, Equatable {
    public var surfaceID: UInt32
    public var title: String
    public var appID: String
    public var width: UInt32
    public var height: UInt32
    public init(surfaceID: UInt32, title: String, appID: String, width: UInt32, height: UInt32) {
        self.surfaceID = surfaceID
        self.title = title
        self.appID = appID
        self.width = width
        self.height = height
    }
}

public struct PopupOpened: Sendable, Equatable {
    public var surfaceID: UInt32
    public var parentSurfaceID: UInt32
    public var x: Int32
    public var y: Int32
    public var width: UInt32
    public var height: UInt32
    public init(surfaceID: UInt32, parentSurfaceID: UInt32, x: Int32, y: Int32, width: UInt32, height: UInt32) {
        self.surfaceID = surfaceID
        self.parentSurfaceID = parentSurfaceID
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct CursorShape: Sendable, Equatable {
    public var shape: String
    public init(shape: String) { self.shape = shape }
}

public struct WindowMetadata: Sendable, Equatable {
    public var surfaceID: UInt32
    public var title: String?
    public var appID: String?
    public init(surfaceID: UInt32, title: String?, appID: String?) {
        self.surfaceID = surfaceID
        self.title = title
        self.appID = appID
    }
}

public struct WindowClosed: Sendable, Equatable {
    public var surfaceID: UInt32
    public init(surfaceID: UInt32) { self.surfaceID = surfaceID }
}

public struct FrameUpdate: Sendable, Equatable {
    public var surfaceID: UInt32
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var scale: UInt32
    public var pixelFormat: String
    public var rectX: UInt32
    public var rectY: UInt32
    public var rectW: UInt32
    public var rectH: UInt32
    public var compression: String
    public var payload: Data

    public init(
        surfaceID: UInt32,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        scale: UInt32,
        pixelFormat: String,
        rectX: UInt32,
        rectY: UInt32,
        rectW: UInt32,
        rectH: UInt32,
        compression: String,
        payload: Data
    ) {
        self.surfaceID = surfaceID
        self.width = width
        self.height = height
        self.stride = stride
        self.scale = scale
        self.pixelFormat = pixelFormat
        self.rectX = rectX
        self.rectY = rectY
        self.rectW = rectW
        self.rectH = rectH
        self.compression = compression
        self.payload = payload
    }
}

public struct SetStreamMode: Sendable, Equatable {
    public var mode: String
    public init(mode: String) { self.mode = mode }
}

public struct VideoFrame: Sendable, Equatable {
    public var surfaceID: UInt32
    public var width: UInt32
    public var height: UInt32
    public var scale: UInt32
    public var codec: String
    public var encoder: String
    public var ptsMs: UInt64
    public var keyframe: Bool
    public var payload: Data

    public init(
        surfaceID: UInt32,
        width: UInt32,
        height: UInt32,
        scale: UInt32,
        codec: String,
        encoder: String,
        ptsMs: UInt64,
        keyframe: Bool,
        payload: Data
    ) {
        self.surfaceID = surfaceID
        self.width = width
        self.height = height
        self.scale = scale
        self.codec = codec
        self.encoder = encoder
        self.ptsMs = ptsMs
        self.keyframe = keyframe
        self.payload = payload
    }
}

public struct SessionExited: Sendable, Equatable {
    public var sessionID: String
    public var exitCode: Int32?
    public init(sessionID: String, exitCode: Int32?) {
        self.sessionID = sessionID
        self.exitCode = exitCode
    }
}

public struct DataError: Sendable, Equatable {
    public var code: String
    public var message: String
    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public enum DataPlaneCodec {
    public static func encodeFrame(_ message: DataMessage) throws -> Data {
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

    public static func decodeFrame(_ data: Data) throws -> DataMessage {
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

    private static func cborInt(_ n: Int32) -> CBORValue {
        n >= 0 ? .unsigned(UInt64(n)) : .negative(Int64(n))
    }

    private static func encodeMessage(_ message: DataMessage) -> CBORValue {
        switch message {
        case .attachSession(let v):
            return .map([(.text("attach_session"), .map([(.text("session_id"), .text(v.sessionID))]))])
        case .attachInput(let v):
            return .map([(.text("attach_input"), .map([(.text("session_id"), .text(v.sessionID))]))])
        case .configureWindow(let v):
            return .map([(.text("configure_window"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("width"), .unsigned(UInt64(v.width))),
                (.text("height"), .unsigned(UInt64(v.height))),
                (.text("scale_factor"), .unsigned(UInt64(v.scaleFactor))),
            ]))])
        case .closeWindow(let v):
            return .map([(.text("close_window"), .map([(.text("surface_id"), .unsigned(UInt64(v.surfaceID)))]))])
        case .windowFocus(let v):
            return .map([(.text("window_focus"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("focused"), .bool(v.focused)),
            ]))])
        case .pointerMotion(let v):
            return .map([(.text("pointer_motion"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("x_fixed"), cborInt(v.xFixed)),
                (.text("y_fixed"), cborInt(v.yFixed)),
                (.text("time_ms"), .unsigned(UInt64(v.timeMs))),
            ]))])
        case .pointerLeave(let v):
            return .map([(.text("pointer_leave"), .map([(.text("surface_id"), .unsigned(UInt64(v.surfaceID)))]))])
        case .clipboardUpdate(let v):
            return .map([(.text("clipboard_update"), .map([
                (.text("mime_type"), .text(v.mimeType)),
                (.text("data"), .bytes(v.data)),
            ]))])
        case .windowHints(let v):
            return .map([(.text("window_hints"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("min_width"), .unsigned(UInt64(v.minWidth))),
                (.text("min_height"), .unsigned(UInt64(v.minHeight))),
                (.text("max_width"), .unsigned(UInt64(v.maxWidth))),
                (.text("max_height"), .unsigned(UInt64(v.maxHeight))),
            ]))])
        case .pointerButton(let v):
            return .map([(.text("pointer_button"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("button"), .unsigned(UInt64(v.button))),
                (.text("pressed"), .bool(v.pressed)),
                (.text("time_ms"), .unsigned(UInt64(v.timeMs))),
            ]))])
        case .pointerAxis(let v):
            return .map([(.text("pointer_axis"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("dx_fixed"), cborInt(v.dxFixed)),
                (.text("dy_fixed"), cborInt(v.dyFixed)),
                (.text("time_ms"), .unsigned(UInt64(v.timeMs))),
            ]))])
        case .keyboardKey(let v):
            return .map([(.text("keyboard_key"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("keycode"), .unsigned(UInt64(v.keycode))),
                (.text("pressed"), .bool(v.pressed)),
                (.text("time_ms"), .unsigned(UInt64(v.timeMs))),
            ]))])
        case .keyboardModifiers(let v):
            return .map([(.text("keyboard_modifiers"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("depressed"), .unsigned(UInt64(v.depressed))),
                (.text("latched"), .unsigned(UInt64(v.latched))),
                (.text("locked"), .unsigned(UInt64(v.locked))),
                (.text("group"), .unsigned(UInt64(v.group))),
            ]))])
        case .setStreamMode(let v):
            return .map([(.text("set_stream_mode"), .map([(.text("mode"), .text(v.mode))]))])
        case .sessionReady(let v):
            return .map([(.text("session_ready"), .map([(.text("session_id"), .text(v.sessionID))]))])
        case .windowOpened(let v):
            return .map([(.text("window_opened"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("title"), .text(v.title)),
                (.text("app_id"), .text(v.appID)),
                (.text("width"), .unsigned(UInt64(v.width))),
                (.text("height"), .unsigned(UInt64(v.height))),
            ]))])
        case .popupOpened(let v):
            return .map([(.text("popup_opened"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("parent_surface_id"), .unsigned(UInt64(v.parentSurfaceID))),
                (.text("x"), cborInt(v.x)),
                (.text("y"), cborInt(v.y)),
                (.text("width"), .unsigned(UInt64(v.width))),
                (.text("height"), .unsigned(UInt64(v.height))),
            ]))])
        case .cursorShape(let v):
            return .map([(.text("cursor_shape"), .map([(.text("shape"), .text(v.shape))]))])
        case .windowMetadata(let v):
            return .map([(.text("window_metadata"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("title"), v.title.map { .text($0) } ?? .null),
                (.text("app_id"), v.appID.map { .text($0) } ?? .null),
            ]))])
        case .windowClosed(let v):
            return .map([(.text("window_closed"), .map([(.text("surface_id"), .unsigned(UInt64(v.surfaceID)))]))])
        case .frameUpdate(let v):
            return .map([(.text("frame_update"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("width"), .unsigned(UInt64(v.width))),
                (.text("height"), .unsigned(UInt64(v.height))),
                (.text("stride"), .unsigned(UInt64(v.stride))),
                (.text("scale"), .unsigned(UInt64(v.scale))),
                (.text("pixel_format"), .text(v.pixelFormat)),
                (.text("rect_x"), .unsigned(UInt64(v.rectX))),
                (.text("rect_y"), .unsigned(UInt64(v.rectY))),
                (.text("rect_w"), .unsigned(UInt64(v.rectW))),
                (.text("rect_h"), .unsigned(UInt64(v.rectH))),
                (.text("compression"), .text(v.compression)),
                (.text("payload"), .bytes(v.payload)),
            ]))])
        case .videoFrame(let v):
            return .map([(.text("video_frame"), .map([
                (.text("surface_id"), .unsigned(UInt64(v.surfaceID))),
                (.text("width"), .unsigned(UInt64(v.width))),
                (.text("height"), .unsigned(UInt64(v.height))),
                (.text("scale"), .unsigned(UInt64(v.scale))),
                (.text("codec"), .text(v.codec)),
                (.text("encoder"), .text(v.encoder)),
                (.text("pts_ms"), .unsigned(v.ptsMs)),
                (.text("keyframe"), .bool(v.keyframe)),
                (.text("payload"), .bytes(v.payload)),
            ]))])
        case .sessionExited(let v):
            return .map([(.text("session_exited"), .map([
                (.text("session_id"), .text(v.sessionID)),
                (.text("exit_code"), v.exitCode.map(cborInt) ?? .null),
            ]))])
        case .dataError(let v):
            return .map([(.text("data_error"), .map([
                (.text("code"), .text(v.code)),
                (.text("message"), .text(v.message)),
            ]))])
        }
    }

    private static func decodeMessage(_ value: CBORValue) throws -> DataMessage {
        guard case .map(let entries) = value, entries.count == 1,
              case .text(let tag) = entries[0].0,
              case .map(let bodyEntries) = entries[0].1 else {
            throw CBORError.typeMismatch(expected: "single-entry tagged data message")
        }

        var body: [String: CBORValue] = [:]
        body.reserveCapacity(bodyEntries.count)
        for (k, v) in bodyEntries {
            guard case .text(let key) = k else { throw CBORError.typeMismatch(expected: "string key") }
            body[key] = v
        }

        func reqUInt32(_ key: String) throws -> UInt32 {
            guard case .unsigned(let n) = body[key] else { throw CBORError.missingField(key) }
            return UInt32(n)
        }
        func reqUInt64(_ key: String) throws -> UInt64 {
            guard case .unsigned(let n) = body[key] else { throw CBORError.missingField(key) }
            return n
        }
        func reqInt32(_ key: String) throws -> Int32 {
            switch body[key] {
            case .unsigned(let n): return Int32(n)
            case .negative(let n): return Int32(n)
            default: throw CBORError.missingField(key)
            }
        }
        func optInt32(_ key: String) throws -> Int32? {
            switch body[key] {
            case nil, .null: return nil
            case .unsigned(let n): return Int32(n)
            case .negative(let n): return Int32(n)
            default: throw CBORError.typeMismatch(expected: "int or null for \(key)")
            }
        }
        func reqText(_ key: String) throws -> String {
            guard case .text(let s) = body[key] else { throw CBORError.missingField(key) }
            return s
        }
        func optText(_ key: String) throws -> String? {
            switch body[key] {
            case nil, .null: return nil
            case .text(let s): return s
            default: throw CBORError.typeMismatch(expected: "text or null for \(key)")
            }
        }
        func reqBool(_ key: String) throws -> Bool {
            guard case .bool(let b) = body[key] else { throw CBORError.missingField(key) }
            return b
        }
        func reqBytes(_ key: String) throws -> Data {
            guard case .bytes(let b) = body[key] else { throw CBORError.missingField(key) }
            return b
        }

        switch tag {
        case "attach_session":
            return .attachSession(AttachSession(sessionID: try reqText("session_id")))
        case "attach_input":
            return .attachInput(AttachSession(sessionID: try reqText("session_id")))
        case "configure_window":
            return .configureWindow(ConfigureWindow(
                surfaceID: try reqUInt32("surface_id"),
                width: try reqUInt32("width"),
                height: try reqUInt32("height"),
                scaleFactor: try reqUInt32("scale_factor")
            ))
        case "close_window":
            return .closeWindow(CloseWindow(surfaceID: try reqUInt32("surface_id")))
        case "window_focus":
            return .windowFocus(WindowFocus(
                surfaceID: try reqUInt32("surface_id"),
                focused: try reqBool("focused")
            ))
        case "pointer_motion":
            return .pointerMotion(PointerMotion(
                surfaceID: try reqUInt32("surface_id"),
                xFixed: try reqInt32("x_fixed"),
                yFixed: try reqInt32("y_fixed"),
                timeMs: try reqUInt32("time_ms")
            ))
        case "pointer_leave":
            return .pointerLeave(PointerLeave(surfaceID: try reqUInt32("surface_id")))
        case "clipboard_update":
            return .clipboardUpdate(DataClipboardUpdate(
                mimeType: try reqText("mime_type"),
                data: try reqBytes("data")
            ))
        case "window_hints":
            return .windowHints(WindowHints(
                surfaceID: try reqUInt32("surface_id"),
                minWidth: try reqUInt32("min_width"),
                minHeight: try reqUInt32("min_height"),
                maxWidth: try reqUInt32("max_width"),
                maxHeight: try reqUInt32("max_height")
            ))
        case "pointer_button":
            return .pointerButton(PointerButton(
                surfaceID: try reqUInt32("surface_id"),
                button: try reqUInt32("button"),
                pressed: try reqBool("pressed"),
                timeMs: try reqUInt32("time_ms")
            ))
        case "pointer_axis":
            return .pointerAxis(PointerAxis(
                surfaceID: try reqUInt32("surface_id"),
                dxFixed: try reqInt32("dx_fixed"),
                dyFixed: try reqInt32("dy_fixed"),
                timeMs: try reqUInt32("time_ms")
            ))
        case "keyboard_key":
            return .keyboardKey(KeyboardKey(
                surfaceID: try reqUInt32("surface_id"),
                keycode: try reqUInt32("keycode"),
                pressed: try reqBool("pressed"),
                timeMs: try reqUInt32("time_ms")
            ))
        case "keyboard_modifiers":
            return .keyboardModifiers(KeyboardModifiers(
                surfaceID: try reqUInt32("surface_id"),
                depressed: try reqUInt32("depressed"),
                latched: try reqUInt32("latched"),
                locked: try reqUInt32("locked"),
                group: try reqUInt32("group")
            ))
        case "set_stream_mode":
            return .setStreamMode(SetStreamMode(mode: try reqText("mode")))
        case "session_ready":
            return .sessionReady(SessionReady(sessionID: try reqText("session_id")))
        case "window_opened":
            return .windowOpened(WindowOpened(
                surfaceID: try reqUInt32("surface_id"),
                title: try reqText("title"),
                appID: try reqText("app_id"),
                width: try reqUInt32("width"),
                height: try reqUInt32("height")
            ))
        case "popup_opened":
            return .popupOpened(PopupOpened(
                surfaceID: try reqUInt32("surface_id"),
                parentSurfaceID: try reqUInt32("parent_surface_id"),
                x: try reqInt32("x"),
                y: try reqInt32("y"),
                width: try reqUInt32("width"),
                height: try reqUInt32("height")
            ))
        case "cursor_shape":
            return .cursorShape(CursorShape(shape: try reqText("shape")))
        case "window_metadata":
            return .windowMetadata(WindowMetadata(
                surfaceID: try reqUInt32("surface_id"),
                title: try optText("title"),
                appID: try optText("app_id")
            ))
        case "window_closed":
            return .windowClosed(WindowClosed(surfaceID: try reqUInt32("surface_id")))
        case "frame_update":
            return .frameUpdate(FrameUpdate(
                surfaceID: try reqUInt32("surface_id"),
                width: try reqUInt32("width"),
                height: try reqUInt32("height"),
                stride: try reqUInt32("stride"),
                scale: try reqUInt32("scale"),
                pixelFormat: try reqText("pixel_format"),
                rectX: try reqUInt32("rect_x"),
                rectY: try reqUInt32("rect_y"),
                rectW: try reqUInt32("rect_w"),
                rectH: try reqUInt32("rect_h"),
                compression: try reqText("compression"),
                payload: try reqBytes("payload")
            ))
        case "video_frame":
            return .videoFrame(VideoFrame(
                surfaceID: try reqUInt32("surface_id"),
                width: try reqUInt32("width"),
                height: try reqUInt32("height"),
                scale: try reqUInt32("scale"),
                codec: try reqText("codec"),
                encoder: try reqText("encoder"),
                ptsMs: try reqUInt64("pts_ms"),
                keyframe: try reqBool("keyframe"),
                payload: try reqBytes("payload")
            ))
        case "session_exited":
            return .sessionExited(SessionExited(
                sessionID: try reqText("session_id"),
                exitCode: try optInt32("exit_code")
            ))
        case "data_error":
            return .dataError(DataError(
                code: try reqText("code"),
                message: try reqText("message")
            ))
        default:
            throw ControlPlaneError.unknownMessageVariant(tag)
        }
    }
}
