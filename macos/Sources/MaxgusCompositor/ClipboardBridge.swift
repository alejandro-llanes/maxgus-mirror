import AppKit
import Foundation

/// Cross-platform binary file bundle (`MXMF` v1) and streaming chunk (`MXMC` v1) codecs
/// matching `linux/crates/maxgus-wayland/src/clipboard.rs` byte-for-byte.
public enum ClipboardFileBundle {
    public static let mimeType = "application/x-maxgus-files"
    public static let chunkMimeType = "application/x-maxgus-files-chunk"
    public static let inlineMaxBytes: UInt64 = 512 * 1024
    public static let chunkSize: Int = 512 * 1024
    public static let maxStreamBytes: UInt64 = 2 * 1024 * 1024 * 1024

    fileprivate static let magic: [UInt8] = [0x4D, 0x58, 0x4D, 0x46] // "MXMF"
    fileprivate static let chunkMagic: [UInt8] = [0x4D, 0x58, 0x4D, 0x43] // "MXMC"
    fileprivate static let version: UInt8 = 1
    fileprivate static let maxEntries = 512
    fileprivate static let flagDirectory: UInt8 = 1 << 0
    fileprivate static let flagFirstOfEntry: UInt8 = 1 << 1
    fileprivate static let flagFinalOfTransfer: UInt8 = 1 << 2
    fileprivate static let keepRecentBatches = 3

    private struct PackedEntry {
        let isDir: Bool
        let relPath: String
        let mode: UInt32
        let data: Data
    }

    private struct StreamPlanEntry {
        let isDir: Bool
        let sourceURL: URL
        let relPath: String
        let mode: UInt32
        let size: UInt64
    }

    public enum BundleError: LocalizedError, Sendable {
        case empty
        case sizeLimitExceeded(Int)
        case tooManyEntries
        case invalidFormat(String)
        case unsafePath(String)

        public var errorDescription: String? {
            switch self {
            case .empty: "No clipboard files to bundle"
            case .sizeLimitExceeded(let maxMB): "Copied files exceed \(maxMB) MiB clipboard limit"
            case .tooManyEntries: "Copied file count exceeds clipboard limit"
            case .invalidFormat(let msg): "Invalid clipboard file bundle: \(msg)"
            case .unsafePath(let path): "Rejected unsafe path in clipboard bundle: \(path)"
            }
        }
    }

    /// Streams one or more local file/directory URLs to `emit(mimeType, payload)`:
    /// - Small batches (<= 4 MiB) emit one `application/x-maxgus-files` (`MXMF` v1) message.
    /// - Larger files/folders (> 4 MiB, up to 2 GiB) stream 4 MiB `application/x-maxgus-files-chunk`
    ///   (`MXMC` v1) slices directly from disk without buffering the whole file in memory.
    public static func stream(
        urls: [URL],
        maxTotalBytes: UInt64 = maxStreamBytes,
        chunkSize: Int = chunkSize,
        onProgress: ((UInt64, UInt64) async -> Void)? = nil,
        emit: (String, Data) async throws -> Void
    ) async throws {
        guard !urls.isEmpty else { throw BundleError.empty }
        let chunkCap = max(64 * 1024, chunkSize)
        let fm = FileManager.default

        var plan: [StreamPlanEntry] = []
        var totalBytes: UInt64 = 9
        var usedRoots: Set<String> = []

        for rawURL in urls where rawURL.isFileURL {
            let resolved = resolveLocalURL(rawURL)
            let base = resolved.lastPathComponent
            guard !base.isEmpty, base != ".", base != ".." else { continue }

            var rootName = base
            var suffix = 2
            while !usedRoots.insert(rootName).inserted {
                rootName = "\(base)-\(suffix)"
                suffix += 1
            }

            try collectPlanEntry(
                url: resolved,
                relPath: rootName,
                fm: fm,
                plan: &plan,
                totalBytes: &totalBytes,
                maxTotalBytes: maxTotalBytes,
                depth: 0
            )
        }

        guard !plan.isEmpty else { throw BundleError.empty }

        // Fast single-shot path for small files/folders
        if totalBytes <= inlineMaxBytes && totalBytes <= UInt64(chunkCap) {
            let bundle = try pack(urls: urls, maxTotalBytes: Int(inlineMaxBytes))
            try await emit(mimeType, bundle)
            return
        }

        // Streaming chunked path (MXMC v1)
        var transferID = UInt64.random(in: 1...UInt64.max)
        if transferID == 0 { transferID = 1 }

        let totalPayloadBytes = plan.reduce(UInt64(0)) { $0 + $1.size }
        var sentBytes: UInt64 = 0

        for (idx, entry) in plan.enumerated() {
            let isLastEntry = (idx + 1 == plan.count)
            let relBytes = Data(entry.relPath.utf8)
            guard relBytes.count <= Int(UInt16.max) else {
                throw BundleError.invalidFormat("relative path too long")
            }

            if entry.isDir {
                var flags = flagDirectory | flagFirstOfEntry
                if isLastEntry { flags |= flagFinalOfTransfer }
                let chunk = encodeChunk(
                    transferID: transferID,
                    flags: flags,
                    mode: entry.mode,
                    relBytes: relBytes,
                    data: Data()
                )
                try await emit(chunkMimeType, chunk)
                continue
            }

            if entry.size == 0 {
                var flags = flagFirstOfEntry
                if isLastEntry { flags |= flagFinalOfTransfer }
                let chunk = encodeChunk(
                    transferID: transferID,
                    flags: flags,
                    mode: entry.mode,
                    relBytes: relBytes,
                    data: Data()
                )
                try await emit(chunkMimeType, chunk)
                continue
            }

            let handle = try FileHandle(forReadingFrom: entry.sourceURL)
            defer { try? handle.close() }

            var remaining = entry.size
            var first = true
            while remaining > 0 {
                let toRead = Int(min(remaining, UInt64(chunkCap)))
                let slice = try handle.read(upToCount: toRead) ?? Data()
                if slice.isEmpty {
                    if first || isLastEntry {
                        var flags: UInt8 = first ? flagFirstOfEntry : 0
                        if isLastEntry { flags |= flagFinalOfTransfer }
                        let chunk = encodeChunk(
                            transferID: transferID,
                            flags: flags,
                            mode: entry.mode,
                            relBytes: relBytes,
                            data: Data()
                        )
                        try await emit(chunkMimeType, chunk)
                    }
                    break
                }
                remaining = remaining >= UInt64(slice.count) ? remaining - UInt64(slice.count) : 0
                var flags: UInt8 = first ? flagFirstOfEntry : 0
                if remaining == 0 && isLastEntry {
                    flags |= flagFinalOfTransfer
                }
                first = false

                let chunk = encodeChunk(
                    transferID: transferID,
                    flags: flags,
                    mode: entry.mode,
                    relBytes: relBytes,
                    data: slice
                )
                try await emit(chunkMimeType, chunk)
                sentBytes += UInt64(slice.count)
                if let onProgress, totalPayloadBytes > 0 {
                    await onProgress(sentBytes, totalPayloadBytes)
                }
            }
        }
    }

    private static func encodeChunk(
        transferID: UInt64,
        flags: UInt8,
        mode: UInt32,
        relBytes: Data,
        data: Data
    ) -> Data {
        var out = Data(capacity: 20 + relBytes.count + data.count)
        out.append(contentsOf: chunkMagic)
        out.append(version)
        var tidBE = transferID.bigEndian
        withUnsafeBytes(of: &tidBE) { out.append(contentsOf: $0) }
        out.append(flags)
        var modeBE = mode.bigEndian
        withUnsafeBytes(of: &modeBE) { out.append(contentsOf: $0) }
        var relLenBE = UInt16(relBytes.count).bigEndian
        withUnsafeBytes(of: &relLenBE) { out.append(contentsOf: $0) }
        out.append(relBytes)
        out.append(data)
        return out
    }

    /// Packs one or more local file/directory URLs into an `MXMF` v1 payload.
    public static func pack(urls: [URL], maxTotalBytes: Int) throws -> Data {
        guard !urls.isEmpty else { throw BundleError.empty }
        let fm = FileManager.default
        var entries: [PackedEntry] = []
        var totalBytes = 9
        var usedRoots: Set<String> = []

        for rawURL in urls where rawURL.isFileURL {
            let resolved = resolveLocalURL(rawURL)
            let base = resolved.lastPathComponent
            guard !base.isEmpty, base != ".", base != ".." else { continue }

            var rootName = base
            var suffix = 2
            while !usedRoots.insert(rootName).inserted {
                rootName = "\(base)-\(suffix)"
                suffix += 1
            }

            try collectEntry(
                url: resolved,
                relPath: rootName,
                fm: fm,
                entries: &entries,
                totalBytes: &totalBytes,
                maxTotalBytes: maxTotalBytes,
                depth: 0
            )
        }

        guard !entries.isEmpty else { throw BundleError.empty }

        var out = Data(capacity: totalBytes)
        out.append(contentsOf: magic)
        out.append(version)
        var countBE = UInt32(entries.count).bigEndian
        withUnsafeBytes(of: &countBE) { out.append(contentsOf: $0) }

        for entry in entries {
            let relBytes = Data(entry.relPath.utf8)
            guard relBytes.count <= Int(UInt16.max) else {
                throw BundleError.invalidFormat("relative path too long")
            }
            out.append(entry.isDir ? flagDirectory : 0)
            var relLenBE = UInt16(relBytes.count).bigEndian
            withUnsafeBytes(of: &relLenBE) { out.append(contentsOf: $0) }
            out.append(relBytes)
            var modeBE = entry.mode.bigEndian
            withUnsafeBytes(of: &modeBE) { out.append(contentsOf: $0) }
            var dataLenBE = UInt64(entry.data.count).bigEndian
            withUnsafeBytes(of: &dataLenBE) { out.append(contentsOf: $0) }
            out.append(entry.data)
        }
        return out
    }

    /// Unpacks an `MXMF` v1 payload into a private per-batch staging folder under `NSTemporaryDirectory()`
    /// and returns the top-level staged `file://` URLs suitable for `NSPasteboard.writeObjects`.
    public static func unpackAndStage(_ data: Data, rootDirectory: URL? = nil) throws -> [URL] {
        let batchDir = try createStagingBatchDirectory(rootDirectory: rootDirectory)
        return try unpack(data, into: batchDir)
    }

    /// Unpacks an `MXMF` v1 payload directly into `batchDir` with strict path traversal checks.
    public static func unpack(_ rawData: Data, into batchDir: URL) throws -> [URL] {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        guard data.count >= 9 else { throw BundleError.invalidFormat("bundle truncated") }
        guard Array(data[0..<4]) == magic else { throw BundleError.invalidFormat("bad magic") }
        guard data[4] == version else { throw BundleError.invalidFormat("unsupported version \(data[4])") }

        let count = Int(readUInt32BE(data, at: 5))
        guard count > 0 && count <= maxEntries else {
            throw BundleError.invalidFormat("invalid entry count \(count)")
        }

        let fm = FileManager.default
        var pos = 9
        var topLevelOrder: [String] = []
        var topLevelSeen: Set<String> = []

        for _ in 0..<count {
            guard pos + 3 <= data.count else { throw BundleError.invalidFormat("truncated header") }
            let flags = data[pos]
            let isDir = (flags & flagDirectory) != 0
            let relLen = Int(readUInt16BE(data, at: pos + 1))
            pos += 3

            guard pos + relLen + 12 <= data.count else {
                throw BundleError.invalidFormat("truncated metadata")
            }
            guard let relStr = String(data: data[pos..<(pos + relLen)], encoding: .utf8) else {
                throw BundleError.invalidFormat("non-UTF8 relative path")
            }
            pos += relLen

            let mode = readUInt32BE(data, at: pos)
            pos += 4

            let dataLen64 = readUInt64BE(data, at: pos)
            pos += 8
            guard dataLen64 <= UInt64(data.count - pos) else {
                throw BundleError.invalidFormat("truncated entry data")
            }
            let dataLen = Int(dataLen64)
            let payload = data[pos..<(pos + dataLen)]
            pos += dataLen

            let components = try sanitizeRelativeComponents(relStr)
            if let first = components.first, topLevelSeen.insert(first).inserted {
                topLevelOrder.append(first)
            }

            var target = batchDir
            for comp in components {
                target.appendPathComponent(comp, isDirectory: false)
            }

            if isDir {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                let safeMode = Int((mode & 0o777) | 0o700)
                try? fm.setAttributes([.posixPermissions: safeMode], ofItemAtPath: target.path)
            } else {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(payload).write(to: target, options: [.atomic])
                let safeMode = Int((mode & 0o777) | 0o600)
                try? fm.setAttributes([.posixPermissions: safeMode], ofItemAtPath: target.path)
            }
        }

        return topLevelOrder.map { batchDir.appendingPathComponent($0) }
    }

    fileprivate static func createStagingBatchDirectory(rootDirectory: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let root = rootDirectory ?? fm.temporaryDirectory
            .appendingPathComponent("maxgus-clipboard", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)

        pruneOldBatches(in: root, keep: keepRecentBatches)

        let batchDir = root.appendingPathComponent("copy-\(UUID().uuidString.prefix(12).lowercased())", isDirectory: true)
        try fm.createDirectory(at: batchDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: batchDir.path)
        return batchDir
    }

    private static func resolveLocalURL(_ url: URL) -> URL {
        if let filePath = (url as NSURL).filePathURL {
            return filePath.standardizedFileURL
        }
        let std = url.standardizedFileURL
        if std.path.hasPrefix("/.file/") {
            return std.resolvingSymlinksInPath()
        }
        return std
    }

    private static func collectPlanEntry(
        url: URL,
        relPath: String,
        fm: FileManager,
        plan: inout [StreamPlanEntry],
        totalBytes: inout UInt64,
        maxTotalBytes: UInt64,
        depth: Int
    ) throws {
        guard depth <= 16 else { throw BundleError.invalidFormat("directory nesting limit exceeded") }
        guard plan.count < maxEntries else { throw BundleError.tooManyEntries }

        let targetURL = depth == 0 ? url.resolvingSymlinksInPath() : url
        let attrs = try fm.attributesOfItem(atPath: targetURL.path)
        if depth > 0 && (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return
        }

        let fileType = attrs[.type] as? FileAttributeType
        let rawMode = (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0
        let mode = rawMode & 0o777
        let overhead = UInt64(1 + 2 + relPath.utf8.count + 4 + 8)

        if fileType == .typeDirectory {
            totalBytes += overhead
            guard totalBytes <= maxTotalBytes else {
                throw BundleError.sizeLimitExceeded(Int(maxTotalBytes / (1024 * 1024)))
            }
            plan.append(StreamPlanEntry(
                isDir: true,
                sourceURL: targetURL,
                relPath: relPath,
                mode: mode == 0 ? 0o755 : mode,
                size: 0
            ))
            let children = try fm.contentsOfDirectory(
                at: targetURL,
                includingPropertiesForKeys: nil,
                options: []
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                let name = child.lastPathComponent
                guard !name.isEmpty, name != ".", name != ".." else { continue }
                try collectPlanEntry(
                    url: child,
                    relPath: "\(relPath)/\(name)",
                    fm: fm,
                    plan: &plan,
                    totalBytes: &totalBytes,
                    maxTotalBytes: maxTotalBytes,
                    depth: depth + 1
                )
            }
        } else if fileType == .typeRegular {
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            totalBytes += overhead + size
            guard totalBytes <= maxTotalBytes else {
                throw BundleError.sizeLimitExceeded(Int(maxTotalBytes / (1024 * 1024)))
            }
            plan.append(StreamPlanEntry(
                isDir: false,
                sourceURL: targetURL,
                relPath: relPath,
                mode: mode == 0 ? 0o644 : mode,
                size: size
            ))
        }
    }

    private static func collectEntry(
        url: URL,
        relPath: String,
        fm: FileManager,
        entries: inout [PackedEntry],
        totalBytes: inout Int,
        maxTotalBytes: Int,
        depth: Int
    ) throws {
        guard depth <= 16 else { throw BundleError.invalidFormat("directory nesting limit exceeded") }
        guard entries.count < maxEntries else { throw BundleError.tooManyEntries }

        let attrs: [FileAttributeKey: Any]
        if depth == 0 {
            let resolved = url.resolvingSymlinksInPath()
            attrs = try fm.attributesOfItem(atPath: resolved.path)
        } else {
            attrs = try fm.attributesOfItem(atPath: url.path)
            if (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                return
            }
        }

        let fileType = attrs[.type] as? FileAttributeType
        let rawMode = (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0
        let mode = rawMode & 0o777
        let overhead = 1 + 2 + relPath.utf8.count + 4 + 8

        if fileType == .typeDirectory {
            totalBytes += overhead
            guard totalBytes <= maxTotalBytes else {
                throw BundleError.sizeLimitExceeded(maxTotalBytes / (1024 * 1024))
            }
            entries.append(PackedEntry(
                isDir: true,
                relPath: relPath,
                mode: mode == 0 ? 0o755 : mode,
                data: Data()
            ))
            let children = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: []
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                let name = child.lastPathComponent
                guard !name.isEmpty, name != ".", name != ".." else { continue }
                try collectEntry(
                    url: child,
                    relPath: "\(relPath)/\(name)",
                    fm: fm,
                    entries: &entries,
                    totalBytes: &totalBytes,
                    maxTotalBytes: maxTotalBytes,
                    depth: depth + 1
                )
            }
        } else if fileType == .typeRegular {
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            totalBytes += overhead + size
            guard totalBytes <= maxTotalBytes else {
                throw BundleError.sizeLimitExceeded(maxTotalBytes / (1024 * 1024))
            }
            let targetURL = depth == 0 ? url.resolvingSymlinksInPath() : url
            let fileData = try Data(contentsOf: targetURL, options: [.mappedIfSafe])
            guard fileData.count <= maxTotalBytes else {
                throw BundleError.sizeLimitExceeded(maxTotalBytes / (1024 * 1024))
            }
            entries.append(PackedEntry(
                isDir: false,
                relPath: relPath,
                mode: mode == 0 ? 0o644 : mode,
                data: fileData
            ))
        }
    }

    fileprivate static func sanitizeRelativeComponents(_ raw: String) throws -> [String] {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\0"), !raw.contains("\\") else {
            throw BundleError.unsafePath(raw)
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { throw BundleError.unsafePath(raw) }
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw BundleError.unsafePath(raw)
            }
        }
        return parts
    }

    private static func pruneOldBatches(in root: URL, keep: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        let batches = items
            .filter { $0.lastPathComponent.hasPrefix("copy-") }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
        guard batches.count > keep else { return }
        for old in batches.prefix(batches.count - keep) {
            try? fm.removeItem(at: old)
        }
    }

    fileprivate static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    fileprivate static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    fileprivate static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return value
    }
}

/// Stateful disk-streaming assembler for incoming `application/x-maxgus-files-chunk` (`MXMC` v1)
/// transfers from Linux to macOS, supporting files and folders up to 2 GiB with ~4 MiB RAM usage.
public final class ClipboardChunkAssembler {
    private let rootDirectory: URL?
    private var activeTransferID: UInt64?
    private var batchDir: URL?
    private var topLevelOrder: [String] = []
    private var topLevelSeen: Set<String> = []
    public private(set) var totalWritten: UInt64 = 0

    public init(rootDirectory: URL? = nil) {
        self.rootDirectory = rootDirectory
    }

    public func reset() {
        activeTransferID = nil
        batchDir = nil
        topLevelOrder.removeAll()
        topLevelSeen.removeAll()
        totalWritten = 0
    }

    /// Ingests one `MXMC` v1 chunk. Returns the staged top-level `[URL]` once the final chunk completes.
    public func ingestChunk(_ rawChunk: Data) throws -> [URL]? {
        let data = rawChunk.startIndex == 0 ? rawChunk : Data(rawChunk)
        guard data.count >= 20 else {
            throw ClipboardFileBundle.BundleError.invalidFormat("chunk truncated")
        }
        guard Array(data[0..<4]) == ClipboardFileBundle.chunkMagic else {
            throw ClipboardFileBundle.BundleError.invalidFormat("bad chunk magic")
        }
        guard data[4] == ClipboardFileBundle.version else {
            throw ClipboardFileBundle.BundleError.invalidFormat("unsupported chunk version \(data[4])")
        }

        let transferID = ClipboardFileBundle.readUInt64BE(data, at: 5)
        let flags = data[13]
        let isDir = (flags & ClipboardFileBundle.flagDirectory) != 0
        let isFirst = (flags & ClipboardFileBundle.flagFirstOfEntry) != 0
        let isFinal = (flags & ClipboardFileBundle.flagFinalOfTransfer) != 0
        let mode = ClipboardFileBundle.readUInt32BE(data, at: 14)
        let relLen = Int(ClipboardFileBundle.readUInt16BE(data, at: 18))
        guard 20 + relLen <= data.count else {
            throw ClipboardFileBundle.BundleError.invalidFormat("chunk relative path truncated")
        }
        guard let relStr = String(data: data[20..<(20 + relLen)], encoding: .utf8) else {
            throw ClipboardFileBundle.BundleError.invalidFormat("non-UTF8 relative path")
        }
        let payload = data[(20 + relLen)...]
        let components = try ClipboardFileBundle.sanitizeRelativeComponents(relStr)

        let fm = FileManager.default
        if activeTransferID != transferID {
            if let oldDir = batchDir {
                try? fm.removeItem(at: oldDir)
            }
            reset()
            batchDir = try ClipboardFileBundle.createStagingBatchDirectory(rootDirectory: rootDirectory)
            activeTransferID = transferID
        }

        totalWritten += UInt64(payload.count)
        guard totalWritten <= ClipboardFileBundle.maxStreamBytes else {
            reset()
            throw ClipboardFileBundle.BundleError.sizeLimitExceeded(
                Int(ClipboardFileBundle.maxStreamBytes / (1024 * 1024))
            )
        }

        guard let batchDir else {
            throw ClipboardFileBundle.BundleError.invalidFormat("missing staging directory")
        }

        if let first = components.first, topLevelSeen.insert(first).inserted {
            topLevelOrder.append(first)
        }

        var target = batchDir
        for comp in components {
            target.appendPathComponent(comp, isDirectory: false)
        }

        if isDir {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            let safeMode = Int((mode & 0o777) | 0o700)
            try? fm.setAttributes([.posixPermissions: safeMode], ofItemAtPath: target.path)
        } else {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if isFirst {
                fm.createFile(atPath: target.path, contents: Data(payload), attributes: [
                    .posixPermissions: Int((mode & 0o777) | 0o600),
                ])
            } else {
                if !fm.fileExists(atPath: target.path) {
                    fm.createFile(atPath: target.path, contents: nil)
                }
                if !payload.isEmpty {
                    let handle = try FileHandle(forWritingTo: target)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: payload)
                }
            }
        }

        if isFinal {
            let urls = topLevelOrder.map { batchDir.appendingPathComponent($0) }
            reset()
            return urls
        }
        return nil
    }
}

/// Monitors `NSPasteboard.general` on macOS and synchronizes files (up to 2 GiB via
/// 4 MiB streaming chunks), text, and images bidirectionally with the remote Linux daemon.
@MainActor
public final class ClipboardBridge {
    public static let maxClipboardBytes = 50 * 1024 * 1024

    public var isEnabled: Bool = true
    public var onLocalClipboardChanged: (@MainActor (_ mimeType: String, _ data: Data) async -> Void)?
    public var onTransferStatusChanged: (@MainActor @Sendable (_ status: String?) -> Void)?

    private var timer: Timer?
    private var lastSyncedChangeCount: Int
    private var lastAppliedFilePaths: Set<String> = []
    private var streamTask: Task<Void, Never>?
    private let chunkAssembler = ClipboardChunkAssembler()

    public init() {
        self.lastSyncedChangeCount = NSPasteboard.general.changeCount
    }

    public func start() {
        stop()
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollPasteboard()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        streamTask?.cancel()
        streamTask = nil
        onTransferStatusChanged?(nil)
    }

    /// Pushes the current macOS clipboard immediately (e.g., right after connecting).
    /// Caps automatic initial file uploads to 4 MiB so connecting to a remote server does not
    /// unexpectedly saturate Wi-Fi with a stale multi-hundred-MB file from an earlier copy.
    public func syncCurrentClipboardNow(maxInitialFileBytes: UInt64 = 4 * 1024 * 1024) {
        guard isEnabled else { return }
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        syncLocalPasteboard(maxFileBytes: maxInitialFileBytes)
    }

    /// Applies clipboard data copied inside a remote Linux Wayland app onto macOS `NSPasteboard`.
    public func applyRemoteClipboard(mimeType: String, data: Data) {
        guard isEnabled, !data.isEmpty, data.count <= Self.maxClipboardBytes else { return }
        let pb = NSPasteboard.general

        if mimeType == ClipboardFileBundle.chunkMimeType {
            if let stagedURLs = try? chunkAssembler.ingestChunk(data), !stagedURLs.isEmpty {
                applyStagedFileURLs(stagedURLs, to: pb)
                onTransferStatusChanged?(nil)
            } else if chunkAssembler.totalWritten >= 1024 * 1024 {
                let mb = Double(chunkAssembler.totalWritten) / (1024.0 * 1024.0)
                onTransferStatusChanged?(String(format: "Clipboard ↓ %.0f MB", mb))
            }
            return
        }

        chunkAssembler.reset()
        onTransferStatusChanged?(nil)

        if mimeType == ClipboardFileBundle.mimeType {
            guard let stagedURLs = try? ClipboardFileBundle.unpackAndStage(data),
                  !stagedURLs.isEmpty else {
                return
            }
            applyStagedFileURLs(stagedURLs, to: pb)
        } else if mimeType.hasPrefix("text/plain") {
            guard let text = String(data: data, encoding: .utf8) else { return }
            lastAppliedFilePaths.removeAll()
            pb.clearContents()
            pb.setString(text, forType: .string)
            lastSyncedChangeCount = pb.changeCount
        } else if mimeType == "image/png" {
            lastAppliedFilePaths.removeAll()
            pb.clearContents()
            pb.setData(data, forType: .png)
            lastSyncedChangeCount = pb.changeCount
        }
    }

    private func applyStagedFileURLs(_ stagedURLs: [URL], to pb: NSPasteboard) {
        pb.clearContents()
        pb.writeObjects(stagedURLs as [NSURL])
        lastAppliedFilePaths = Set(stagedURLs.map { $0.standardizedFileURL.path })
        lastSyncedChangeCount = pb.changeCount
    }

    private func pollPasteboard() {
        guard isEnabled else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastSyncedChangeCount else { return }
        lastSyncedChangeCount = currentCount
        syncLocalPasteboard(maxFileBytes: ClipboardFileBundle.maxStreamBytes)
    }

    private func syncLocalPasteboard(maxFileBytes: UInt64) {
        let pb = NSPasteboard.general

        // 1. Check copied files/folders FIRST (Finder also attaches filename text as `.string`,
        //    so file URLs must take priority over plain text).
        let rawObjects = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        let fileURLs = (rawObjects ?? []).filter(\.isFileURL)
        if !fileURLs.isEmpty {
            let normalizedPaths = Set(fileURLs.map { url -> String in
                if let filePath = (url as NSURL).filePathURL {
                    return filePath.standardizedFileURL.path
                }
                let std = url.standardizedFileURL
                return std.path.hasPrefix("/.file/") ? std.resolvingSymlinksInPath().path : std.path
            })
            if !lastAppliedFilePaths.isEmpty && normalizedPaths == lastAppliedFilePaths {
                return
            }
            lastAppliedFilePaths.removeAll()

            streamTask?.cancel()
            let deliver: @MainActor @Sendable (String, Data) async -> Void = { [weak self] mime, payload in
                guard let self, self.isEnabled, !Task.isCancelled else { return }
                await self.onLocalClipboardChanged?(mime, payload)
            }
            let reportStatus: @MainActor @Sendable (String?) -> Void = { [weak self] status in
                self?.onTransferStatusChanged?(status)
            }
            streamTask = Task.detached(priority: .userInitiated) {
                defer {
                    Task { @MainActor in
                        reportStatus(nil)
                    }
                }
                do {
                    try await ClipboardFileBundle.stream(
                        urls: fileURLs,
                        maxTotalBytes: maxFileBytes,
                        onProgress: { sent, total in
                            guard total >= 1024 * 1024 else { return }
                            let pct = min(100, Int((Double(sent) / Double(total)) * 100.0))
                            let sentMB = Double(sent) / (1024.0 * 1024.0)
                            let totalMB = Double(total) / (1024.0 * 1024.0)
                            await reportStatus(String(format: "Clipboard ↑ %d%% (%.0f/%.0f MB)", pct, sentMB, totalMB))
                        }
                    ) { mime, payload in
                        try Task.checkCancellation()
                        await deliver(mime, payload)
                    }
                } catch is CancellationError {
                    // Superseded by a newer copy
                } catch {
                    fputs("[maxgus-clipboard] file stream skipped: \(error.localizedDescription)\n", stderr)
                }
            }
            return
        }

        lastAppliedFilePaths.removeAll()
        streamTask?.cancel()

        // 2. Plain text
        if let text = pb.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            if data.count <= Self.maxClipboardBytes {
                streamTask = Task { @MainActor [weak self] in
                    await self?.onLocalClipboardChanged?("text/plain;charset=utf-8", data)
                }
                return
            }
        }

        // 3. PNG image
        if let png = pb.data(forType: .png), !png.isEmpty, png.count <= Self.maxClipboardBytes {
            streamTask = Task { @MainActor [weak self] in
                await self?.onLocalClipboardChanged?("image/png", png)
            }
            return
        }

        // 4. TIFF image (macOS screenshots / Preview / Safari "Copy Image") -> convert to PNG
        if let tiff = pb.data(forType: .tiff),
           !tiff.isEmpty,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           !png.isEmpty,
           png.count <= Self.maxClipboardBytes {
            streamTask = Task { @MainActor [weak self] in
                await self?.onLocalClipboardChanged?("image/png", png)
            }
        }
    }
}
