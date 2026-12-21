import AppKit
import Foundation
import MaxgusCompositor
import MaxgusProtocol
import Testing

@Suite("Runtime App Shim & ICNS Encoder")
struct AppShimTests {
    @Test("ICNSEncoder produces valid Apple icns header and PNG chunks")
    func icnsEncoding() throws {
        let fallback = ICNSEncoder.makeFallbackIcon(appName: "Firefox", pixels: 128)
        let data = try #require(ICNSEncoder.encode(image: fallback))
        #expect(data.count > 64)

        // Header: "icns" + big-endian total byte length
        let magic = String(data: data.subdata(in: 0..<4), encoding: .ascii)
        #expect(magic == "icns")
        let totalLen = data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        #expect(Int(totalLen) == data.count)

        // Walk chunks and verify PNG magic inside ic07/ic08/ic09
        var offset = 8
        var seenTypes: [String] = []
        let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        while offset + 8 <= data.count {
            let chunkType = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkLen = Int(data.subdata(in: (offset + 4)..<(offset + 8)).withUnsafeBytes {
                $0.load(as: UInt32.self).bigEndian
            })
            #expect(chunkLen > 16)
            #expect(offset + chunkLen <= data.count)
            let payloadPrefix = data.subdata(in: (offset + 8)..<(offset + 16))
            #expect(payloadPrefix == pngSignature)
            seenTypes.append(chunkType)
            offset += chunkLen
        }
        #expect(offset == data.count)
        #expect(seenTypes == ["ic07", "ic08", "ic09"])
    }

    @Test("AppShimBuilder sanitizes host and app identifiers safely")
    func sanitizeIdentifiers() {
        #expect(AppShimBuilder.sanitizeIdentifierComponent("fedoravm.local") == "fedoravm-local")
        #expect(AppShimBuilder.sanitizeIdentifierComponent("org.mozilla.firefox") == "org-mozilla-firefox")
        #expect(AppShimBuilder.sanitizeIdentifierComponent("  /weird..name!  ") == "weird-name")
        #expect(AppShimBuilder.sanitizeIdentifierComponent("///") == "app")
    }

    @Test("AppShimBuilder generates complete runtime .app shim bundle")
    func prepareRuntimeShimBundle() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("maxgus-shim-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // Create a dummy executable stand-in for MaxgusAppProxy
        let fakeProxy = tmpRoot.appendingPathComponent("MaxgusAppProxy")
        try "#!/bin/sh\nexit 0\n".write(to: fakeProxy, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeProxy.path)

        let shimsDir = tmpRoot.appendingPathComponent("AppShims", isDirectory: true)
        let bundleURL = try AppShimBuilder.prepareRuntimeShim(
            host: "fedoravm",
            appID: "org.mozilla.firefox",
            appName: "Firefox",
            icon: nil,
            proxyBinaryURL: fakeProxy,
            shimsDirectory: shimsDir
        )

        #expect(bundleURL.lastPathComponent == "fedoravm-org-mozilla-firefox.app")
        let exePath = bundleURL.appendingPathComponent("Contents/MacOS/MaxgusAppProxy").path
        #expect(fm.isExecutableFile(atPath: exePath))

        let icnsPath = bundleURL.appendingPathComponent("Contents/Resources/AppIcon.icns").path
        let pngPath = bundleURL.appendingPathComponent("Contents/Resources/AppIcon.png").path
        #expect(fm.fileExists(atPath: icnsPath))
        #expect(fm.fileExists(atPath: pngPath))

        let plistData = try Data(contentsOf: bundleURL.appendingPathComponent("Contents/Info.plist"))
        let plist = try #require(
            PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        #expect(plist["CFBundleDisplayName"] as? String == "Firefox")
        #expect(plist["CFBundleName"] as? String == "Firefox")
        #expect(plist["CFBundleExecutable"] as? String == "MaxgusAppProxy")
        #expect(plist["CFBundleIconFile"] as? String == "AppIcon")
        #expect(plist["CFBundleIdentifier"] as? String == "com.maxgus.mirror.shim.fedoravm.org-mozilla-firefox")
    }

    @Test("ProxySocketServer and ProxySocketConnection roundtrip framed DataMessages")
    func proxyUnixSocketRoundtrip() async throws {
        let server = try ProxySocketServer()
        let path = server.socketPath
        let acceptTask = Task { try await server.acceptClient(timeoutSeconds: 5.0) }

        let client = try ProxySocketConnection.connect(socketPath: path)
        let accepted = try await acceptTask.value
        defer {
            client.close()
            accepted.close()
        }

        // Socket file is unlinked immediately after accept so /tmp stays clean
        #expect(!FileManager.default.fileExists(atPath: path))

        let downstream = DataMessage.windowMetadata(WindowMetadata(
            surfaceID: 7,
            title: "Firefox — Maxgus-mirror",
            appID: "org.mozilla.firefox"
        ))
        try accepted.sendMessage(downstream)
        let gotDown = try client.readMessage()
        #expect(gotDown == downstream)

        let upstream = DataMessage.pointerButton(PointerButton(
            surfaceID: 7,
            button: 272,
            pressed: true,
            timeMs: 12345
        ))
        try client.sendMessage(upstream)
        let gotUp = try accepted.readMessage()
        #expect(gotUp == upstream)
    }

    @Test("ClipboardFileBundle packs and unpacks files and directories matching Rust MXMF v1 format")
    func clipboardFileBundleRoundtrip() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("maxgus-cb-test-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tmpRoot.appendingPathComponent("src", isDirectory: true)
        let subDir = srcDir.appendingPathComponent("Project Files", isDirectory: true)
        let dstDir = tmpRoot.appendingPathComponent("dst", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let fileA = srcDir.appendingPathComponent("résumé (1).txt")
        let fileB = subDir.appendingPathComponent("notes.md")
        try Data("hello from macOS".utf8).write(to: fileA)
        try Data("# Shared Notes".utf8).write(to: fileB)

        let packed = try ClipboardFileBundle.pack(urls: [fileA, subDir], maxTotalBytes: 1024 * 1024)
        // Verify exact MXMF v1 header layout (4-byte magic + 1-byte version + 4-byte BE count)
        #expect(String(data: packed.subdata(in: 0..<4), encoding: .ascii) == "MXMF")
        #expect(packed[4] == 1)

        let staged = try ClipboardFileBundle.unpack(packed, into: dstDir)
        #expect(staged.count == 2)
        #expect(staged.map(\.lastPathComponent) == ["résumé (1).txt", "Project Files"])
        #expect(try Data(contentsOf: dstDir.appendingPathComponent("résumé (1).txt")) == Data("hello from macOS".utf8))
        #expect(try Data(contentsOf: dstDir.appendingPathComponent("Project Files/notes.md")) == Data("# Shared Notes".utf8))

        // Verify path traversal is strictly rejected
        var bad = Data([0x4D, 0x58, 0x4D, 0x46, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00])
        let evilPath = Data("../escape.txt".utf8)
        bad.append(contentsOf: [UInt8(evilPath.count >> 8), UInt8(evilPath.count & 0xFF)])
        bad.append(evilPath)
        bad.append(contentsOf: [0x00, 0x00, 0x01, 0xA4]) // 0o644
        bad.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 4])
        bad.append(Data("evil".utf8))
        #expect(throws: Error.self) {
            _ = try ClipboardFileBundle.unpack(bad, into: dstDir)
        }
    }

    @Test("ClipboardFileBundle.stream and ClipboardChunkAssembler roundtrip multi-chunk large files")
    func clipboardChunkedStreamRoundtrip() async throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("maxgus-chunk-test-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tmpRoot.appendingPathComponent("src", isDirectory: true)
        let subDir = srcDir.appendingPathComponent("Pkg", isDirectory: true)
        let stageRoot = tmpRoot.appendingPathComponent("stage", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // 200 KiB payload streamed in 64 KiB chunks -> 4 chunks for .rpm + dir + empty file
        let bigPayload = Data((0..<200_000).map { UInt8($0 % 251) })
        let rpmURL = srcDir.appendingPathComponent("opencode-desktop-linux-x86_64.rpm")
        let emptyURL = subDir.appendingPathComponent("empty.txt")
        try bigPayload.write(to: rpmURL)
        try Data().write(to: emptyURL)

        var emitted: [(String, Data)] = []
        try await ClipboardFileBundle.stream(
            urls: [rpmURL, subDir],
            maxTotalBytes: ClipboardFileBundle.maxStreamBytes,
            chunkSize: 64 * 1024
        ) { mime, data in
            emitted.append((mime, data))
        }

        #expect(emitted.count >= 5)
        #expect(emitted.allSatisfy { $0.0 == ClipboardFileBundle.chunkMimeType })
        #expect(String(data: emitted[0].1.subdata(in: 0..<4), encoding: .ascii) == "MXMC")

        let assembler = ClipboardChunkAssembler(rootDirectory: stageRoot)
        var finalURLs: [URL]?
        for (_, chunk) in emitted {
            #expect(finalURLs == nil)
            finalURLs = try assembler.ingestChunk(chunk)
        }

        let staged = try #require(finalURLs)
        #expect(staged.count == 2)
        #expect(staged[0].lastPathComponent == "opencode-desktop-linux-x86_64.rpm")
        #expect(try Data(contentsOf: staged[0]) == bigPayload)
        #expect(try Data(contentsOf: staged[1].appendingPathComponent("empty.txt")).isEmpty)
    }
}
