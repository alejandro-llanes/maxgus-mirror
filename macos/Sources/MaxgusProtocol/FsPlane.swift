import Foundation

/// Specification of a single macOS folder exported to Linux over `maxgus-mirror-fs/1`.
public struct FsShareSpec: Sendable, Equatable {
    public var name: String
    public var readOnly: Bool

    public init(name: String, readOnly: Bool) {
        self.name = name
        self.readOnly = readOnly
    }
}

/// Initial mount configuration sent from macOS to Linux daemon.
public struct FsMountConfig: Sendable, Equatable {
    public var mountPoint: String
    public var shares: [FsShareSpec]

    public init(mountPoint: String = "", shares: [FsShareSpec]) {
        self.mountPoint = mountPoint
        self.shares = shares
    }
}

/// Mount status response returned by the Linux daemon.
public struct FsMountStatus: Sendable, Equatable {
    public var active: Bool
    public var mountPoint: String
    public var message: String

    public init(active: Bool, mountPoint: String, message: String) {
        self.active = active
        self.mountPoint = mountPoint
        self.message = message
    }
}

public struct FsAttr: Sendable, Equatable {
    public var kind: String
    public var size: UInt64
    public var mode: UInt32
    public var nlink: UInt32
    public var atimeSec: Int64
    public var atimeNsec: UInt32
    public var mtimeSec: Int64
    public var mtimeNsec: UInt32
    public var ctimeSec: Int64
    public var ctimeNsec: UInt32

    public init(
        kind: String,
        size: UInt64,
        mode: UInt32,
        nlink: UInt32,
        atimeSec: Int64,
        atimeNsec: UInt32,
        mtimeSec: Int64,
        mtimeNsec: UInt32,
        ctimeSec: Int64,
        ctimeNsec: UInt32
    ) {
        self.kind = kind
        self.size = size
        self.mode = mode
        self.nlink = nlink
        self.atimeSec = atimeSec
        self.atimeNsec = atimeNsec
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.ctimeSec = ctimeSec
        self.ctimeNsec = ctimeNsec
    }
}

public struct FsDirEntry: Sendable, Equatable {
    public var name: String
    public var attr: FsAttr

    public init(name: String, attr: FsAttr) {
        self.name = name
        self.attr = attr
    }
}

public struct FsRequestEnvelope: Sendable, Equatable {
    public var reqID: UInt64
    public var op: FsRequest

    public init(reqID: UInt64, op: FsRequest) {
        self.reqID = reqID
        self.op = op
    }
}

public struct FsResponseEnvelope: Sendable, Equatable {
    public var reqID: UInt64
    public var result: FsResponse

    public init(reqID: UInt64, result: FsResponse) {
        self.reqID = reqID
        self.result = result
    }
}

public enum FsRequest: Sendable, Equatable {
    case lookup(share: String, relPath: String)
    case getAttr(share: String, relPath: String, fh: UInt64?)
    case setAttr(
        share: String,
        relPath: String,
        fh: UInt64?,
        size: UInt64?,
        mode: UInt32?,
        atimeSec: Int64?,
        atimeNsec: UInt32?,
        mtimeSec: Int64?,
        mtimeNsec: UInt32?
    )
    case readDir(share: String, relPath: String)
    case open(share: String, relPath: String, read: Bool, write: Bool, truncate: Bool, append: Bool)
    case create(share: String, relPath: String, mode: UInt32, read: Bool, write: Bool, exclusive: Bool, truncate: Bool)
    case read(fh: UInt64, offset: UInt64, size: UInt32)
    case write(fh: UInt64, offset: UInt64, data: Data)
    case flush(fh: UInt64)
    case fsync(fh: UInt64, datasync: Bool)
    case release(fh: UInt64)
    case mkdir(share: String, relPath: String, mode: UInt32)
    case unlink(share: String, relPath: String)
    case rmdir(share: String, relPath: String)
    case rename(share: String, oldRelPath: String, newRelPath: String, noreplace: Bool)
    case readlink(share: String, relPath: String)
    case symlink(share: String, relPath: String, target: String)
    case statFs(share: String?)
}

public enum FsResponse: Sendable, Equatable {
    case ok
    case attr(FsAttr)
    case dirEntries([FsDirEntry])
    case opened(fh: UInt64, attr: FsAttr)
    case data(Data)
    case written(UInt32)
    case linkTarget(String)
    case statFs(blocks: UInt64, bfree: UInt64, bavail: UInt64, files: UInt64, ffree: UInt64, bsize: UInt32, namelen: UInt32)
    case error(errno: String, message: String)
}

public enum FsPlaneCodec {
    public static func encodeMountConfig(_ cfg: FsMountConfig) throws -> Data {
        let sharesValue: [CBORValue] = cfg.shares.map {
            .map([
                (.text("name"), .text($0.name)),
                (.text("read_only"), .bool($0.readOnly)),
            ])
        }
        return try frame(.map([
            (.text("mount_point"), .text(cfg.mountPoint)),
            (.text("shares"), .array(sharesValue)),
        ]))
    }

    public static func decodeMountStatus(_ data: Data) throws -> FsMountStatus {
        let value = try unframe(data)
        let body = try expectMap(value)
        return FsMountStatus(
            active: try reqBool(body, "active"),
            mountPoint: try reqText(body, "mount_point"),
            message: try reqText(body, "message")
        )
    }

    public static func encodeRequest(_ env: FsRequestEnvelope) throws -> Data {
        try frame(.map([
            (.text("req_id"), .unsigned(env.reqID)),
            (.text("op"), encodeRequestOp(env.op)),
        ]))
    }

    public static func decodeRequest(_ data: Data) throws -> FsRequestEnvelope {
        let value = try unframe(data)
        let body = try expectMap(value)
        let reqID = try reqUInt64(body, "req_id")
        guard let opVal = body["op"] else { throw CBORError.missingField("op") }
        return FsRequestEnvelope(reqID: reqID, op: try decodeRequestOp(opVal))
    }

    public static func encodeResponse(_ env: FsResponseEnvelope) throws -> Data {
        try frame(.map([
            (.text("req_id"), .unsigned(env.reqID)),
            (.text("result"), encodeResponseValue(env.result)),
        ]))
    }

    public static func decodeResponse(_ data: Data) throws -> FsResponseEnvelope {
        let value = try unframe(data)
        let body = try expectMap(value)
        let reqID = try reqUInt64(body, "req_id")
        guard let resVal = body["result"] else { throw CBORError.missingField("result") }
        return FsResponseEnvelope(reqID: reqID, result: try decodeResponseValue(resVal))
    }

    // MARK: - Internal framing & helpers

    private static func frame(_ value: CBORValue) throws -> Data {
        let payload = CBORCodec.encode(value)
        guard payload.count <= ProtocolConstants.maxFrameSize else {
            throw ControlPlaneError.frameTooLarge(payload.count)
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var out = Data(capacity: ProtocolConstants.frameHeaderLength + payload.count)
        withUnsafeBytes(of: &lengthBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    private static func unframe(_ data: Data) throws -> CBORValue {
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
            return try CBORCodec.decode(payload)
        } catch let err as CBORError {
            throw ControlPlaneError.cbor(err)
        }
    }

    private static func cborInt64(_ n: Int64) -> CBORValue {
        n >= 0 ? .unsigned(UInt64(n)) : .negative(n)
    }

    private static func encodeAttr(_ a: FsAttr) -> CBORValue {
        .map([
            (.text("kind"), .text(a.kind)),
            (.text("size"), .unsigned(a.size)),
            (.text("mode"), .unsigned(UInt64(a.mode))),
            (.text("nlink"), .unsigned(UInt64(a.nlink))),
            (.text("atime_sec"), cborInt64(a.atimeSec)),
            (.text("atime_nsec"), .unsigned(UInt64(a.atimeNsec))),
            (.text("mtime_sec"), cborInt64(a.mtimeSec)),
            (.text("mtime_nsec"), .unsigned(UInt64(a.mtimeNsec))),
            (.text("ctime_sec"), cborInt64(a.ctimeSec)),
            (.text("ctime_nsec"), .unsigned(UInt64(a.ctimeNsec))),
        ])
    }

    private static func decodeAttr(_ value: CBORValue) throws -> FsAttr {
        let m = try expectMap(value)
        return FsAttr(
            kind: try reqText(m, "kind"),
            size: try reqUInt64(m, "size"),
            mode: try reqUInt32(m, "mode"),
            nlink: try reqUInt32(m, "nlink"),
            atimeSec: try reqInt64(m, "atime_sec"),
            atimeNsec: try reqUInt32(m, "atime_nsec"),
            mtimeSec: try reqInt64(m, "mtime_sec"),
            mtimeNsec: try reqUInt32(m, "mtime_nsec"),
            ctimeSec: try reqInt64(m, "ctime_sec"),
            ctimeNsec: try reqUInt32(m, "ctime_nsec")
        )
    }

    private static func encodeRequestOp(_ op: FsRequest) -> CBORValue {
        switch op {
        case .lookup(let share, let relPath):
            return .map([(.text("lookup"), .map([(.text("share"), .text(share)), (.text("rel_path"), .text(relPath))]))])
        case .getAttr(let share, let relPath, let fh):
            return .map([(.text("get_attr"), .map([
                (.text("share"), .text(share)),
                (.text("rel_path"), .text(relPath)),
                (.text("fh"), fh.map { .unsigned($0) } ?? .null),
            ]))])
        case .setAttr(let share, let relPath, let fh, let size, let mode, let atimeSec, let atimeNsec, let mtimeSec, let mtimeNsec):
            return .map([(.text("set_attr"), .map([
                (.text("share"), .text(share)),
                (.text("rel_path"), .text(relPath)),
                (.text("fh"), fh.map { .unsigned($0) } ?? .null),
                (.text("size"), size.map { .unsigned($0) } ?? .null),
                (.text("mode"), mode.map { .unsigned(UInt64($0)) } ?? .null),
                (.text("atime_sec"), atimeSec.map(cborInt64) ?? .null),
                (.text("atime_nsec"), atimeNsec.map { .unsigned(UInt64($0)) } ?? .null),
                (.text("mtime_sec"), mtimeSec.map(cborInt64) ?? .null),
                (.text("mtime_nsec"), mtimeNsec.map { .unsigned(UInt64($0)) } ?? .null),
            ]))])
        case .readDir(let share, let relPath):
            return .map([(.text("read_dir"), .map([(.text("share"), .text(share)), (.text("rel_path"), .text(relPath))]))])
        case .open(let share, let relPath, let read, let write, let truncate, let append):
            return .map([(.text("open"), .map([
                (.text("share"), .text(share)),
                (.text("rel_path"), .text(relPath)),
                (.text("read"), .bool(read)),
                (.text("write"), .bool(write)),
                (.text("truncate"), .bool(truncate)),
                (.text("append"), .bool(append)),
            ]))])
        case .create(let share, let relPath, let mode, let read, let write, let exclusive, let truncate):
            return .map([(.text("create"), .map([
                (.text("share"), .text(share)),
                (.text("rel_path"), .text(relPath)),
                (.text("mode"), .unsigned(UInt64(mode))),
                (.text("read"), .bool(read)),
                (.text("write"), .bool(write)),
                (.text("exclusive"), .bool(exclusive)),
                (.text("truncate"), .bool(truncate)),
            ]))])
        case .read(let fh, let offset, let size):
            return .map([(.text("read"), .map([
                (.text("fh"), .unsigned(fh)),
                (.text("offset"), .unsigned(offset)),
                (.text("size"), .unsigned(UInt64(size))),
            ]))])
        case .write(let fh, let offset, let data):
            return .map([(.text("write"), .map([
                (.text("fh"), .unsigned(fh)),
                (.text("offset"), .unsigned(offset)),
                (.text("data"), .bytes(data)),
            ]))])
        case .flush(let fh):
            return .map([(.text("flush"), .map([(.text("fh"), .unsigned(fh))]))])
        case .fsync(let fh, let datasync):
            return .map([(.text("fsync"), .map([
                (.text("fh"), .unsigned(fh)),
                (.text("datasync"), .bool(datasync)),
            ]))])
        case .release(let fh):
            return .map([(.text("release"), .map([(.text("fh"), .unsigned(fh))]))])
        case .mkdir(let share, let relPath, let mode):
            return .map([(.text("mkdir"), .map([
                (.text("share"), .text(share)),
                (.text("rel_path"), .text(relPath)),
                (.text("mode"), .unsigned(UInt64(mode))),
            ]))])
        case .unlink(let share, let relPath):
            return .map([(.text("unlink"), .map([(.text("share"), .text(share)), (.text("rel_path"), .text(relPath))]))])
        case .rmdir(let share, let relPath):
            return .map([(.text("rmdir"), .map([(.text("share"), .text(share)), (.text("rel_path"), .text(relPath))]))])
        case .rename(let share, let oldRelPath, let newRelPath, let noreplace):
            return .map([(.text("rename"), .map([
                (.text("share"), .text(share)),
                (.text("old_rel_path"), .text(oldRelPath)),
                (.text("new_rel_path"), .text(newRelPath)),
                (.text("noreplace"), .bool(noreplace)),
            ]))])
        case .readlink(let share, let relPath):
            return .map([(.text("readlink"), .map([(.text("share"), .text(share)), (.text("rel_path"), .text(relPath))]))])
        case .symlink(let share, let relPath, let target):
            return .map([(.text("symlink"), .map([
                (.text("share"), .text(share)),
                (.text("rel_path"), .text(relPath)),
                (.text("target"), .text(target)),
            ]))])
        case .statFs(let share):
            return .map([(.text("stat_fs"), .map([(.text("share"), share.map { .text($0) } ?? .null)]))])
        }
    }

    private static func decodeRequestOp(_ value: CBORValue) throws -> FsRequest {
        guard case .map(let entries) = value, entries.count == 1,
              case .text(let tag) = entries[0].0 else {
            throw CBORError.typeMismatch(expected: "single-entry tagged fs request")
        }
        let body = try expectMap(entries[0].1)
        switch tag {
        case "lookup":
            return .lookup(share: try reqText(body, "share"), relPath: try reqText(body, "rel_path"))
        case "get_attr":
            return .getAttr(
                share: try reqText(body, "share"),
                relPath: try reqText(body, "rel_path"),
                fh: try optUInt64(body, "fh")
            )
        case "set_attr":
            return .setAttr(
                share: try reqText(body, "share"),
                relPath: try reqText(body, "rel_path"),
                fh: try optUInt64(body, "fh"),
                size: try optUInt64(body, "size"),
                mode: try optUInt32(body, "mode"),
                atimeSec: try optInt64(body, "atime_sec"),
                atimeNsec: try optUInt32(body, "atime_nsec"),
                mtimeSec: try optInt64(body, "mtime_sec"),
                mtimeNsec: try optUInt32(body, "mtime_nsec")
            )
        case "read_dir":
            return .readDir(share: try reqText(body, "share"), relPath: try reqText(body, "rel_path"))
        case "open":
            return .open(
                share: try reqText(body, "share"),
                relPath: try reqText(body, "rel_path"),
                read: try reqBool(body, "read"),
                write: try reqBool(body, "write"),
                truncate: try reqBool(body, "truncate"),
                append: try reqBool(body, "append")
            )
        case "create":
            return .create(
                share: try reqText(body, "share"),
                relPath: try reqText(body, "rel_path"),
                mode: try reqUInt32(body, "mode"),
                read: try reqBool(body, "read"),
                write: try reqBool(body, "write"),
                exclusive: try reqBool(body, "exclusive"),
                truncate: try reqBool(body, "truncate")
            )
        case "read":
            return .read(
                fh: try reqUInt64(body, "fh"),
                offset: try reqUInt64(body, "offset"),
                size: try reqUInt32(body, "size")
            )
        case "write":
            return .write(
                fh: try reqUInt64(body, "fh"),
                offset: try reqUInt64(body, "offset"),
                data: try reqBytes(body, "data")
            )
        case "flush":
            return .flush(fh: try reqUInt64(body, "fh"))
        case "fsync":
            return .fsync(fh: try reqUInt64(body, "fh"), datasync: try reqBool(body, "datasync"))
        case "release":
            return .release(fh: try reqUInt64(body, "fh"))
        case "mkdir":
            return .mkdir(
                share: try reqText(body, "share"),
                relPath: try reqText(body, "rel_path"),
                mode: try reqUInt32(body, "mode")
            )
        case "unlink":
            return .unlink(share: try reqText(body, "share"), relPath: try reqText(body, "rel_path"))
        case "rmdir":
            return .rmdir(share: try reqText(body, "share"), relPath: try reqText(body, "rel_path"))
        case "rename":
            return .rename(
                share: try reqText(body, "share"),
                oldRelPath: try reqText(body, "old_rel_path"),
                newRelPath: try reqText(body, "new_rel_path"),
                noreplace: try reqBool(body, "noreplace")
            )
        case "readlink":
            return .readlink(share: try reqText(body, "share"), relPath: try reqText(body, "rel_path"))
        case "symlink":
            return .symlink(
                share: try reqText(body, "share"),
                relPath: try reqText(body, "rel_path"),
                target: try reqText(body, "target")
            )
        case "stat_fs":
            return .statFs(share: try optText(body, "share"))
        default:
            throw ControlPlaneError.unknownMessageVariant(tag)
        }
    }

    private static func encodeResponseValue(_ res: FsResponse) -> CBORValue {
        switch res {
        case .ok:
            return .map([(.text("ok"), .map([]))])
        case .attr(let a):
            return .map([(.text("attr"), encodeAttr(a))])
        case .dirEntries(let list):
            let items: [CBORValue] = list.map {
                .map([
                    (.text("name"), .text($0.name)),
                    (.text("attr"), encodeAttr($0.attr)),
                ])
            }
            return .map([(.text("dir_entries"), .map([(.text("entries"), .array(items))]))])
        case .opened(let fh, let attr):
            return .map([(.text("opened"), .map([
                (.text("fh"), .unsigned(fh)),
                (.text("attr"), encodeAttr(attr)),
            ]))])
        case .data(let bytes):
            return .map([(.text("data"), .map([(.text("data"), .bytes(bytes))]))])
        case .written(let n):
            return .map([(.text("written"), .map([(.text("bytes"), .unsigned(UInt64(n)))]))])
        case .linkTarget(let target):
            return .map([(.text("link_target"), .map([(.text("target"), .text(target))]))])
        case .statFs(let blocks, let bfree, let bavail, let files, let ffree, let bsize, let namelen):
            return .map([(.text("stat_fs"), .map([
                (.text("blocks"), .unsigned(blocks)),
                (.text("bfree"), .unsigned(bfree)),
                (.text("bavail"), .unsigned(bavail)),
                (.text("files"), .unsigned(files)),
                (.text("ffree"), .unsigned(ffree)),
                (.text("bsize"), .unsigned(UInt64(bsize))),
                (.text("namelen"), .unsigned(UInt64(namelen))),
            ]))])
        case .error(let errno, let message):
            return .map([(.text("error"), .map([
                (.text("errno"), .text(errno)),
                (.text("message"), .text(message)),
            ]))])
        }
    }

    private static func decodeResponseValue(_ value: CBORValue) throws -> FsResponse {
        guard case .map(let entries) = value, entries.count == 1,
              case .text(let tag) = entries[0].0 else {
            throw CBORError.typeMismatch(expected: "single-entry tagged fs response")
        }
        let body = try expectMap(entries[0].1)
        switch tag {
        case "ok":
            return .ok
        case "attr":
            return .attr(try decodeAttr(entries[0].1))
        case "dir_entries":
            guard case .array(let arr) = body["entries"] else {
                throw CBORError.missingField("entries")
            }
            var list: [FsDirEntry] = []
            list.reserveCapacity(arr.count)
            for item in arr {
                let m = try expectMap(item)
                let name = try reqText(m, "name")
                guard let attrVal = m["attr"] else { throw CBORError.missingField("attr") }
                list.append(FsDirEntry(name: name, attr: try decodeAttr(attrVal)))
            }
            return .dirEntries(list)
        case "opened":
            let fh = try reqUInt64(body, "fh")
            guard let attrVal = body["attr"] else { throw CBORError.missingField("attr") }
            return .opened(fh: fh, attr: try decodeAttr(attrVal))
        case "data":
            return .data(try reqBytes(body, "data"))
        case "written":
            return .written(try reqUInt32(body, "bytes"))
        case "link_target":
            return .linkTarget(try reqText(body, "target"))
        case "stat_fs":
            return .statFs(
                blocks: try reqUInt64(body, "blocks"),
                bfree: try reqUInt64(body, "bfree"),
                bavail: try reqUInt64(body, "bavail"),
                files: try reqUInt64(body, "files"),
                ffree: try reqUInt64(body, "ffree"),
                bsize: try reqUInt32(body, "bsize"),
                namelen: try reqUInt32(body, "namelen")
            )
        case "error":
            return .error(errno: try reqText(body, "errno"), message: try reqText(body, "message"))
        default:
            throw ControlPlaneError.unknownMessageVariant(tag)
        }
    }

    private static func expectMap(_ value: CBORValue) throws -> [String: CBORValue] {
        guard case .map(let entries) = value else {
            throw CBORError.typeMismatch(expected: "map")
        }
        var dict: [String: CBORValue] = [:]
        dict.reserveCapacity(entries.count)
        for (k, v) in entries {
            guard case .text(let key) = k else {
                throw CBORError.typeMismatch(expected: "string key")
            }
            dict[key] = v
        }
        return dict
    }

    private static func reqText(_ body: [String: CBORValue], _ key: String) throws -> String {
        guard case .text(let s) = body[key] else { throw CBORError.missingField(key) }
        return s
    }

    private static func optText(_ body: [String: CBORValue], _ key: String) throws -> String? {
        switch body[key] {
        case nil, .null: return nil
        case .text(let s): return s
        default: throw CBORError.typeMismatch(expected: "text or null for \(key)")
        }
    }

    private static func reqBool(_ body: [String: CBORValue], _ key: String) throws -> Bool {
        guard case .bool(let b) = body[key] else { throw CBORError.missingField(key) }
        return b
    }

    private static func reqUInt32(_ body: [String: CBORValue], _ key: String) throws -> UInt32 {
        guard case .unsigned(let n) = body[key] else { throw CBORError.missingField(key) }
        return UInt32(n)
    }

    private static func optUInt32(_ body: [String: CBORValue], _ key: String) throws -> UInt32? {
        switch body[key] {
        case nil, .null: return nil
        case .unsigned(let n): return UInt32(n)
        default: throw CBORError.typeMismatch(expected: "uint32 or null for \(key)")
        }
    }

    private static func reqUInt64(_ body: [String: CBORValue], _ key: String) throws -> UInt64 {
        guard case .unsigned(let n) = body[key] else { throw CBORError.missingField(key) }
        return n
    }

    private static func optUInt64(_ body: [String: CBORValue], _ key: String) throws -> UInt64? {
        switch body[key] {
        case nil, .null: return nil
        case .unsigned(let n): return n
        default: throw CBORError.typeMismatch(expected: "uint64 or null for \(key)")
        }
    }

    private static func reqInt64(_ body: [String: CBORValue], _ key: String) throws -> Int64 {
        switch body[key] {
        case .unsigned(let n): return Int64(n)
        case .negative(let n): return n
        default: throw CBORError.missingField(key)
        }
    }

    private static func optInt64(_ body: [String: CBORValue], _ key: String) throws -> Int64? {
        switch body[key] {
        case nil, .null: return nil
        case .unsigned(let n): return Int64(n)
        case .negative(let n): return n
        default: throw CBORError.typeMismatch(expected: "int64 or null for \(key)")
        }
    }

    private static func reqBytes(_ body: [String: CBORValue], _ key: String) throws -> Data {
        guard case .bytes(let b) = body[key] else { throw CBORError.missingField(key) }
        return b
    }
}
