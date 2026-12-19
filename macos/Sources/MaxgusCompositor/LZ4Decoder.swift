import Compression
import Foundation

public enum LZ4Error: Error, Sendable, Equatable, LocalizedError {
    case truncatedHeader
    case invalidUncompressedSize(Int)
    case decompressionFailed(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader: "LZ4 payload missing 4-byte uncompressed length prefix"
        case .invalidUncompressedSize(let n): "Invalid LZ4 uncompressed size: \(n)"
        case .decompressionFailed(let exp, let act): "LZ4 decompression size mismatch: expected \(exp), got \(act)"
        }
    }
}

/// Decompresses `lz4_flex::compress_prepend_size` buffers (`[u32_le uncompressed_len][raw LZ4 block]`)
/// using Apple's native hardware-accelerated `Compression` framework (`COMPRESSION_LZ4_RAW`).
public enum LZ4Decoder {
    public static let maxUncompressedBytes = 256 * 1024 * 1024 // 256 MiB safety cap (up to 8K RGBA frame)

    public static func decompressPrependedSize(_ data: Data) throws -> Data {
        guard data.count >= 4 else {
            throw LZ4Error.truncatedHeader
        }
        let base = data.startIndex
        let uncompressedSize = Int(
            UInt32(data[base])
                | (UInt32(data[base + 1]) << 8)
                | (UInt32(data[base + 2]) << 16)
                | (UInt32(data[base + 3]) << 24)
        )
        guard uncompressedSize >= 0, uncompressedSize <= maxUncompressedBytes else {
            throw LZ4Error.invalidUncompressedSize(uncompressedSize)
        }
        if uncompressedSize == 0 {
            return Data()
        }

        let compressedSlice = data.subdata(in: (base + 4)..<data.endIndex)
        var output = Data(count: uncompressedSize)
        let decodedCount = output.withUnsafeMutableBytes { dstRaw in
            compressedSlice.withUnsafeBytes { srcRaw in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                      let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    dstPtr,
                    uncompressedSize,
                    srcPtr,
                    compressedSlice.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        guard decodedCount == uncompressedSize else {
            throw LZ4Error.decompressionFailed(expected: uncompressedSize, actual: decodedCount)
        }
        return output
    }
}
