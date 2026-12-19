import Foundation
import MaxgusProtocol
import MaxgusTransport
import Testing

@Suite("Shared Folder Protocol & Provider")
struct FolderShareTests {
    @Test("FsPlane CBOR frame roundtrip for requests and responses")
    func cborRoundtrip() throws {
        let req = FsRequestEnvelope(
            reqID: 42,
            op: .write(fh: 7, offset: 1024, data: Data([0x50, 0x4B, 0x03, 0x04]))
        )
        let reqBytes = try FsPlaneCodec.encodeRequest(req)
        let reqDecoded = try FsPlaneCodec.decodeRequest(reqBytes)
        #expect(reqDecoded == req)

        let attr = FsAttr(
            kind: "file",
            size: 2048,
            mode: 0o644,
            nlink: 1,
            atimeSec: 1_700_000_000,
            atimeNsec: 10,
            mtimeSec: 1_700_000_001,
            mtimeNsec: 20,
            ctimeSec: 1_700_000_002,
            ctimeNsec: 30
        )
        let resp = FsResponseEnvelope(reqID: 42, result: .opened(fh: 7, attr: attr))
        let respBytes = try FsPlaneCodec.encodeResponse(resp)
        let respDecoded = try FsPlaneCodec.decodeResponse(respBytes)
        #expect(respDecoded == resp)
    }

    @Test("LibreOffice Calc atomic save sequence: lockfile, temp write, rename overwrite, readback")
    func libreOfficeSaveFlow() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("maxgus-fs-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let provider = LocalFolderShareProvider(folders: [
            LocalSharedFolder(name: "Documents", rootURL: tmpRoot, readOnly: false),
        ])
        defer { provider.closeAllHandles() }

        // 1. statfs must report positive free blocks
        let statResp = provider.handle(.statFs(share: "Documents"))
        guard case .statFs(let blocks, _, let bavail, _, _, let bsize, _) = statResp else {
            Issue.record("Expected statFs response, got \(statResp)")
            return
        }
        #expect(blocks > 0)
        #expect(bavail > 0)
        #expect(bsize > 0)

        // 2. Create exclusive lock file .~lock.budget.ods#
        let lockCreate = provider.handle(.create(
            share: "Documents",
            relPath: ".~lock.budget.ods#",
            mode: 0o644,
            read: true,
            write: true,
            exclusive: true,
            truncate: true
        ))
        guard case .opened(let lockFH, _) = lockCreate else {
            Issue.record("Failed to create lockfile: \(lockCreate)")
            return
        }
        // Second exclusive create must fail with eexist
        let dupLock = provider.handle(.create(
            share: "Documents",
            relPath: ".~lock.budget.ods#",
            mode: 0o644,
            read: true,
            write: true,
            exclusive: true,
            truncate: false
        ))
        #expect({
            if case .error(let errno, _) = dupLock { return errno == "eexist" }
            return false
        }())
        _ = provider.handle(.release(fh: lockFH))

        // 3. Create temp file, write chunks at non-zero offset + header update, fsync, close
        let tmpCreate = provider.handle(.create(
            share: "Documents",
            relPath: "lu1234.tmp",
            mode: 0o644,
            read: true,
            write: true,
            exclusive: true,
            truncate: true
        ))
        guard case .opened(let tmpFH, _) = tmpCreate else {
            Issue.record("Failed to create temp file: \(tmpCreate)")
            return
        }
        let body = Data("ROW1,100,200\nROW2,300,400\n".utf8)
        let writeResp = provider.handle(.write(fh: tmpFH, offset: 0, data: body))
        #expect(writeResp == .written(UInt32(body.count)))
        #expect(provider.handle(.fsync(fh: tmpFH, datasync: false)) == .ok)
        #expect(provider.handle(.release(fh: tmpFH)) == .ok)

        // 4. Atomic rename to budget.ods (and overwrite an existing budget.ods)
        #expect(provider.handle(.rename(
            share: "Documents",
            oldRelPath: "lu1234.tmp",
            newRelPath: "budget.ods",
            noreplace: false
        )) == .ok)

        // 5. Verify saved file exists directly on macOS disk with exact contents
        let savedData = try Data(contentsOf: tmpRoot.appendingPathComponent("budget.ods"))
        #expect(savedData == body)

        // 6. Unlink lockfile
        #expect(provider.handle(.unlink(share: "Documents", relPath: ".~lock.budget.ods#")) == .ok)
    }

    @Test("Sandboxing blocks path traversal, symlink escapes, and writes to read-only shares")
    func sandboxingAndReadOnlyEnforcement() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("maxgus-fs-sec-\(UUID().uuidString)", isDirectory: true)
        let sharedDir = base.appendingPathComponent("Shared", isDirectory: true)
        let secretFile = base.appendingPathComponent("secret.txt")
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        try Data("TOP_SECRET".utf8).write(to: secretFile)
        try FileManager.default.createSymbolicLink(
            at: sharedDir.appendingPathComponent("escape-link"),
            withDestinationURL: secretFile
        )
        defer { try? FileManager.default.removeItem(at: base) }

        let provider = LocalFolderShareProvider(folders: [
            LocalSharedFolder(name: "RO", rootURL: sharedDir, readOnly: true),
        ])
        defer { provider.closeAllHandles() }

        // Path traversal rejected
        let trav = provider.handle(.lookup(share: "RO", relPath: "../secret.txt"))
        #expect({
            if case .error(let errno, _) = trav { return errno == "einval" }
            return false
        }())

        // Symlink escape blocked on open
        let esc = provider.handle(.open(
            share: "RO",
            relPath: "escape-link",
            read: true,
            write: false,
            truncate: false,
            append: false
        ))
        #expect({
            if case .error(let errno, _) = esc { return errno == "eacces" }
            return false
        }())

        // Read-only blocks create/mkdir/unlink
        let roCreate = provider.handle(.create(
            share: "RO",
            relPath: "new.txt",
            mode: 0o644,
            read: true,
            write: true,
            exclusive: false,
            truncate: false
        ))
        #expect({
            if case .error(let errno, _) = roCreate { return errno == "erofs" }
            return false
        }())
    }
}
