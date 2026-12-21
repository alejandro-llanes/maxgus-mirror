import AppKit
import Foundation

/// Cross-platform binary file bundle codec (`MXMF` v1, MIME `application/x-maxgus-files`)
/// matching `linux/crates/maxgus-wayland/src/clipboard.rs` byte-for-byte.
public enum ClipboardFileBundle {
    public static let mimeType = "application/x-maxgus-files"
    private static let magic: [UInt8] = [0x4D, 0x58, 0x4D, 0x46] // "MXMF"
    private static let version: UInt8 = 1
    private static let maxEntries = 512
    private static let flagDirectory: UInt8 = 1 << 0
    private static let keepRecentBatches = 3

    private struct PackedEntry {
        let isDir: Bool
        let relPath: String
        let mode: UInt32
        let data: Data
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
        let fm = FileManager.default
        let root = rootDirectory ?? fm.temporaryDirectory
            .appendingPathComponent("maxgus-clipboard", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)

        pruneOldBatches(in: root, keep: keepRecentBatches)

        let batchDir = root.appendingPathComponent("copy-\(UUID().uuidString.prefix(12).lowercased())", isDirectory: true)
        try fm.createDirectory(at: batchDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: batchDir.path)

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

    private static func sanitizeRelativeComponents(_ raw: String) throws -> [String] {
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

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return value
    }
}

/// Monitors `NSPasteboard.general` on macOS and synchronizes files, text, and images
/// bidirectionally with the remote Linux daemon while preventing echo loops.
@MainActor
public final class ClipboardBridge {
    public static let maxClipboardBytes = 50 * 1024 * 1024

    public var isEnabled: Bool = true
    public var onLocalClipboardChanged: ((_ mimeType: String, _ data: Data) -> Void)?

    private var timer: Timer?
    private var lastSyncedChangeCount: Int
    private var lastAppliedFilePaths: Set<String> = []
    private var packGeneration: UInt64 = 0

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
    }

    /// Pushes the current macOS clipboard immediately (e.g., right after connecting).
    public func syncCurrentClipboardNow() {
        guard isEnabled else { return }
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        syncLocalPasteboard()
    }

    /// Applies clipboard data copied inside a remote Linux Wayland app onto macOS `NSPasteboard`.
    public func applyRemoteClipboard(mimeType: String, data: Data) {
        guard isEnabled, !data.isEmpty, data.count <= Self.maxClipboardBytes else { return }
        let pb = NSPasteboard.general
        if mimeType == ClipboardFileBundle.mimeType {
            guard let stagedURLs = try? ClipboardFileBundle.unpackAndStage(data),
                  !stagedURLs.isEmpty else {
                return
            }
            pb.clearContents()
            pb.writeObjects(stagedURLs as [NSURL])
            lastAppliedFilePaths = Set(stagedURLs.map { $0.standardizedFileURL.path })
            lastSyncedChangeCount = pb.changeCount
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

    private func pollPasteboard() {
        guard isEnabled else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastSyncedChangeCount else { return }
        lastSyncedChangeCount = currentCount
        syncLocalPasteboard()
    }

    private func syncLocalPasteboard() {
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

            packGeneration &+= 1
            let gen = packGeneration
            let maxBytes = Self.maxClipboardBytes
            let deliver: @MainActor @Sendable (Data) -> Void = { [weak self] packed in
                guard let self, self.isEnabled, self.packGeneration == gen else { return }
                self.onLocalClipboardChanged?(ClipboardFileBundle.mimeType, packed)
            }
            Task.detached(priority: .userInitiated) {
                if let packed = try? ClipboardFileBundle.pack(urls: fileURLs, maxTotalBytes: maxBytes) {
                    await deliver(packed)
                }
            }
            return
        }

        lastAppliedFilePaths.removeAll()

        // 2. Plain text
        if let text = pb.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            if data.count <= Self.maxClipboardBytes {
                onLocalClipboardChanged?("text/plain;charset=utf-8", data)
                return
            }
        }

        // 3. PNG image
        if let png = pb.data(forType: .png), !png.isEmpty, png.count <= Self.maxClipboardBytes {
            onLocalClipboardChanged?("image/png", png)
            return
        }

        // 4. TIFF image (macOS screenshots / Preview / Safari "Copy Image") -> convert to PNG
        if let tiff = pb.data(forType: .tiff),
           !tiff.isEmpty,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           !png.isEmpty,
           png.count <= Self.maxClipboardBytes {
            onLocalClipboardChanged?("image/png", png)
        }
    }
}
