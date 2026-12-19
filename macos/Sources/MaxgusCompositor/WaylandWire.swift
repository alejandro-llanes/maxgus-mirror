import CoreGraphics
import Foundation

/// Wayland binary wire message header (8 bytes, little-endian):
/// `[object_id: u32][size: u16 << 16 | opcode: u16]`
public struct WaylandMessageHeader: Sendable, Equatable {
    public static let byteCount = 8

    public var objectID: UInt32
    public var opcode: UInt16
    public var size: UInt16

    public init(objectID: UInt32, opcode: UInt16, size: UInt16) {
        self.objectID = objectID
        self.opcode = opcode
        self.size = size
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteCount)
        var objLE = objectID.littleEndian
        let sizeAndOpcode = (UInt32(size) << 16) | UInt32(opcode)
        var wordLE = sizeAndOpcode.littleEndian
        withUnsafeBytes(of: &objLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &wordLE) { data.append(contentsOf: $0) }
        return data
    }

    public static func decode(from data: Data) -> WaylandMessageHeader? {
        guard data.count >= byteCount else { return nil }
        let base = data.startIndex
        let objectID = UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
        let word = UInt32(data[base + 4])
            | (UInt32(data[base + 5]) << 8)
            | (UInt32(data[base + 6]) << 16)
            | (UInt32(data[base + 7]) << 24)
        let opcode = UInt16(word & 0xFFFF)
        let size = UInt16((word >> 16) & 0xFFFF)
        guard Int(size) >= byteCount else { return nil }
        return WaylandMessageHeader(objectID: objectID, opcode: opcode, size: size)
    }
}

/// Converts macOS backing scale factors (`NSWindow.backingScaleFactor`) to/from
/// Wayland `wp_fractional_scale_v1` fixed-point units (scale * 120).
public enum WaylandScale {
    public static let denominator: Double = 120.0

    public static func toFixed120(_ backingScaleFactor: CGFloat) -> UInt32 {
        UInt32(max(1, Int((Double(backingScaleFactor) * denominator).rounded())))
    }

    public static func fromFixed120(_ fixed: UInt32) -> CGFloat {
        CGFloat(Double(fixed) / denominator)
    }
}
