import Foundation

/// Minimal, strict RFC 8949 CBOR value representation used for cross-language
/// wire compatibility with Rust's `ciborium` crate.
public enum CBORValue: Sendable, Equatable {
    case unsigned(UInt64)
    case negative(Int64)
    case bytes(Data)
    case text(String)
    case array([CBORValue])
    case map([(CBORValue, CBORValue)])
    case bool(Bool)
    case null

    public static func == (lhs: CBORValue, rhs: CBORValue) -> Bool {
        switch (lhs, rhs) {
        case (.unsigned(let a), .unsigned(let b)): a == b
        case (.negative(let a), .negative(let b)): a == b
        case (.bytes(let a), .bytes(let b)): a == b
        case (.text(let a), .text(let b)): a == b
        case (.array(let a), .array(let b)): a == b
        case (.map(let a), .map(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.bool(let a), .bool(let b)): a == b
        case (.null, .null): true
        default: false
        }
    }
}

public enum CBORError: Error, Sendable, Equatable {
    case unexpectedEOF
    case unsupportedMajorType(UInt8)
    case unsupportedAdditionalInfo(UInt8)
    case invalidUTF8
    case trailingBytes(Int)
    case typeMismatch(expected: String)
    case missingField(String)
}

public enum CBORCodec {
    public static func encode(_ value: CBORValue) -> Data {
        var out = Data()
        encode(value, into: &out)
        return out
    }

    public static func decode(_ data: Data) throws -> CBORValue {
        var cursor = Cursor(data: data)
        let value = try decodeValue(&cursor)
        if cursor.remaining > 0 {
            throw CBORError.trailingBytes(cursor.remaining)
        }
        return value
    }

    private static func encode(_ value: CBORValue, into out: inout Data) {
        switch value {
        case .unsigned(let n):
            encodeHead(major: 0, value: n, into: &out)
        case .negative(let n):
            let encoded = UInt64(bitPattern: -1 &- n)
            encodeHead(major: 1, value: encoded, into: &out)
        case .bytes(let bytes):
            encodeHead(major: 2, value: UInt64(bytes.count), into: &out)
            out.append(bytes)
        case .text(let string):
            let utf8 = Data(string.utf8)
            encodeHead(major: 3, value: UInt64(utf8.count), into: &out)
            out.append(utf8)
        case .array(let items):
            encodeHead(major: 4, value: UInt64(items.count), into: &out)
            for item in items {
                encode(item, into: &out)
            }
        case .map(let entries):
            encodeHead(major: 5, value: UInt64(entries.count), into: &out)
            for (k, v) in entries {
                encode(k, into: &out)
                encode(v, into: &out)
            }
        case .bool(let flag):
            out.append(flag ? 0xF5 : 0xF4)
        case .null:
            out.append(0xF6)
        }
    }

    private static func encodeHead(major: UInt8, value: UInt64, into out: inout Data) {
        let prefix = major << 5
        switch value {
        case 0...23:
            out.append(prefix | UInt8(value))
        case 24...UInt64(UInt8.max):
            out.append(prefix | 24)
            out.append(UInt8(value))
        case (UInt64(UInt8.max) + 1)...UInt64(UInt16.max):
            out.append(prefix | 25)
            var be = UInt16(value).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        case (UInt64(UInt16.max) + 1)...UInt64(UInt32.max):
            out.append(prefix | 26)
            var be = UInt32(value).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        default:
            out.append(prefix | 27)
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset: Int = 0

        init(data: Data) {
            self.bytes = Array(data)
        }

        var remaining: Int { bytes.count - offset }

        mutating func readByte() throws -> UInt8 {
            guard offset < bytes.count else { throw CBORError.unexpectedEOF }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func readBytes(_ count: Int) throws -> Data {
            guard count >= 0, remaining >= count else { throw CBORError.unexpectedEOF }
            let slice = bytes[offset..<(offset + count)]
            offset += count
            return Data(slice)
        }

        mutating func readUInt(additionalInfo: UInt8) throws -> UInt64 {
            switch additionalInfo {
            case 0...23:
                return UInt64(additionalInfo)
            case 24:
                return UInt64(try readByte())
            case 25:
                let b0 = UInt64(try readByte())
                let b1 = UInt64(try readByte())
                return (b0 << 8) | b1
            case 26:
                var v: UInt64 = 0
                for _ in 0..<4 { v = (v << 8) | UInt64(try readByte()) }
                return v
            case 27:
                var v: UInt64 = 0
                for _ in 0..<8 { v = (v << 8) | UInt64(try readByte()) }
                return v
            default:
                throw CBORError.unsupportedAdditionalInfo(additionalInfo)
            }
        }
    }

    private static func decodeValue(_ cursor: inout Cursor) throws -> CBORValue {
        let head = try cursor.readByte()
        let major = head >> 5
        let ai = head & 0x1F

        switch major {
        case 0:
            return .unsigned(try cursor.readUInt(additionalInfo: ai))
        case 1:
            let n = try cursor.readUInt(additionalInfo: ai)
            guard n <= UInt64(Int64.max) else {
                throw CBORError.unsupportedAdditionalInfo(ai)
            }
            return .negative(-1 - Int64(n))
        case 2:
            let count = Int(try cursor.readUInt(additionalInfo: ai))
            return .bytes(try cursor.readBytes(count))
        case 3:
            let count = Int(try cursor.readUInt(additionalInfo: ai))
            let data = try cursor.readBytes(count)
            guard let string = String(data: data, encoding: .utf8) else {
                throw CBORError.invalidUTF8
            }
            return .text(string)
        case 4:
            let count = Int(try cursor.readUInt(additionalInfo: ai))
            var items: [CBORValue] = []
            items.reserveCapacity(count)
            for _ in 0..<count {
                items.append(try decodeValue(&cursor))
            }
            return .array(items)
        case 5:
            let count = Int(try cursor.readUInt(additionalInfo: ai))
            var entries: [(CBORValue, CBORValue)] = []
            entries.reserveCapacity(count)
            for _ in 0..<count {
                let k = try decodeValue(&cursor)
                let v = try decodeValue(&cursor)
                entries.append((k, v))
            }
            return .map(entries)
        case 7:
            switch ai {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22: return .null
            default: throw CBORError.unsupportedAdditionalInfo(ai)
            }
        default:
            throw CBORError.unsupportedMajorType(major)
        }
    }
}
