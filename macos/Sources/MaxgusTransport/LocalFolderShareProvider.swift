import Darwin
import Foundation
import MaxgusProtocol

/// A single macOS local folder exported to the Linux FUSE3 mount (`~/MacShared/<name>`).
public struct LocalSharedFolder: Sendable, Equatable {
    public let name: String
    public let rootURL: URL
    public let readOnly: Bool

    public init(name: String, rootURL: URL, readOnly: Bool) {
        self.name = name
        self.rootURL = rootURL.standardizedFileURL
        self.readOnly = readOnly
    }
}

/// Strictly sandboxed macOS filesystem RPC provider for `maxgus-mirror-fs/1`.
///
/// Enforces canonical `realpath` containment inside each exported root folder so
/// `..` traversal or symlink escapes can never access files outside shared directories,
/// and uses real Darwin POSIX `pread`/`pwrite`/`ftruncate`/`renamex_np` file handles
/// so Linux apps like LibreOffice Calc perform atomic saves cleanly.
public final class LocalFolderShareProvider: @unchecked Sendable {
    private struct ShareRoot {
        let name: String
        let canonicalRoot: String
        let readOnly: Bool
    }

    private struct OpenHandle {
        let fd: Int32
        let readOnly: Bool
    }

    private let shares: [String: ShareRoot]
    private let orderedRoots: [ShareRoot]
    private let lock = NSLock()
    private var nextFH: UInt64 = 1
    private var handles: [UInt64: OpenHandle] = [:]

    public init(folders: [LocalSharedFolder]) {
        var map: [String: ShareRoot] = [:]
        var ordered: [ShareRoot] = []
        for folder in folders {
            let rawPath = folder.rootURL.path
            let canonical = Self.canonicalPath(rawPath) ?? folder.rootURL.standardizedFileURL.path
            let trimmed = canonical.count > 1 && canonical.hasSuffix("/")
                ? String(canonical.dropLast())
                : canonical
            let root = ShareRoot(name: folder.name, canonicalRoot: trimmed, readOnly: folder.readOnly)
            map[folder.name] = root
            ordered.append(root)
        }
        self.shares = map
        self.orderedRoots = ordered
    }

    deinit {
        closeAllHandles()
    }

    public func closeAllHandles() {
        lock.lock()
        let toClose = Array(handles.values)
        handles.removeAll()
        lock.unlock()
        for h in toClose {
            _ = Darwin.close(h.fd)
        }
    }

    /// Executes a single `FsRequest` against the sandboxed macOS folders.
    public func handle(_ request: FsRequest) -> FsResponse {
        switch request {
        case .lookup(let share, let relPath):
            return handleStat(share: share, relPath: relPath, fh: nil)
        case .getAttr(let share, let relPath, let fh):
            return handleStat(share: share, relPath: relPath, fh: fh)
        case .setAttr(let share, let relPath, let fh, let size, let mode, let atimeSec, let atimeNsec, let mtimeSec, let mtimeNsec):
            return handleSetAttr(
                share: share,
                relPath: relPath,
                fh: fh,
                size: size,
                mode: mode,
                atimeSec: atimeSec,
                atimeNsec: atimeNsec,
                mtimeSec: mtimeSec,
                mtimeNsec: mtimeNsec
            )
        case .readDir(let share, let relPath):
            return handleReadDir(share: share, relPath: relPath)
        case .open(let share, let relPath, let read, let write, let truncate, let append):
            return handleOpen(
                share: share,
                relPath: relPath,
                read: read,
                write: write,
                truncate: truncate,
                append: append
            )
        case .create(let share, let relPath, let mode, let read, let write, let exclusive, let truncate):
            return handleCreate(
                share: share,
                relPath: relPath,
                mode: mode,
                read: read,
                write: write,
                exclusive: exclusive,
                truncate: truncate
            )
        case .read(let fh, let offset, let size):
            return handleRead(fh: fh, offset: offset, size: size)
        case .write(let fh, let offset, let data):
            return handleWrite(fh: fh, offset: offset, data: data)
        case .flush(let fh):
            return lookupHandle(fh) != nil ? .ok : .error(errno: "ebadf", message: "Invalid file handle")
        case .fsync(let fh, _):
            guard let h = lookupHandle(fh) else {
                return .error(errno: "ebadf", message: "Invalid file handle")
            }
            if Darwin.fsync(h.fd) != 0 {
                return Self.errnoError(Darwin.errno)
            }
            return .ok
        case .release(let fh):
            lock.lock()
            let removed = handles.removeValue(forKey: fh)
            lock.unlock()
            if let removed {
                _ = Darwin.close(removed.fd)
            }
            return .ok
        case .mkdir(let share, let relPath, let mode):
            return handleMkdir(share: share, relPath: relPath, mode: mode)
        case .unlink(let share, let relPath):
            return handleUnlink(share: share, relPath: relPath)
        case .rmdir(let share, let relPath):
            return handleRmdir(share: share, relPath: relPath)
        case .rename(let share, let oldRelPath, let newRelPath, let noreplace):
            return handleRename(share: share, oldRelPath: oldRelPath, newRelPath: newRelPath, noreplace: noreplace)
        case .readlink(let share, let relPath):
            return handleReadlink(share: share, relPath: relPath)
        case .symlink(let share, let relPath, let target):
            return handleSymlink(share: share, relPath: relPath, target: target)
        case .statFs(let share):
            return handleStatFs(share: share)
        }
    }

    // MARK: - Path Sandboxing

    private struct ResolveError: Error {
        let response: FsResponse
    }

    private func resolvePath(
        share: String,
        relPath: String,
        followFinalSymlink: Bool
    ) -> Result<(path: String, root: ShareRoot), ResolveError> {
        guard let root = shares[share] else {
            return .failure(ResolveError(response: .error(errno: "enoent", message: "Unknown share '\(share)'")))
        }
        if relPath.isEmpty {
            return .success((root.canonicalRoot, root))
        }
        if relPath.hasPrefix("/") || relPath.contains("\0") {
            return .failure(ResolveError(response: .error(errno: "einval", message: "Invalid relative path")))
        }
        let parts = relPath.split(separator: "/", omittingEmptySubsequences: false)
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                return .failure(ResolveError(response: .error(errno: "einval", message: "Path traversal rejected")))
            }
        }

        let candidate = root.canonicalRoot + "/" + relPath

        if followFinalSymlink {
            if let resolved = Self.canonicalPath(candidate) {
                guard Self.isContained(resolved, within: root.canonicalRoot) else {
                    return .failure(ResolveError(response: .error(errno: "eacces", message: "Path escapes shared folder")))
                }
                return .success((resolved, root))
            }
        }

        // Verify the parent directory canonically resides inside the shared root.
        let parentURL = URL(fileURLWithPath: candidate).deletingLastPathComponent()
        guard let resolvedParent = Self.canonicalPath(parentURL.path) else {
            return .failure(ResolveError(response: .error(errno: "enoent", message: "Parent directory does not exist")))
        }
        guard Self.isContained(resolvedParent, within: root.canonicalRoot) else {
            return .failure(ResolveError(response: .error(errno: "eacces", message: "Parent escapes shared folder")))
        }

        let leafName = String(parts.last!)
        let safePath = resolvedParent == "/" ? "/\(leafName)" : "\(resolvedParent)/\(leafName)"
        return .success((safePath, root))
    }

    private static func isContained(_ path: String, within root: String) -> Bool {
        if path == root { return true }
        if root == "/" { return path.hasPrefix("/") }
        return path.hasPrefix(root + "/")
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(ptr) }
        return String(cString: ptr)
    }

    // MARK: - POSIX Operations

    private func handleStat(share: String, relPath: String, fh: UInt64?) -> FsResponse {
        if let fh, let handle = lookupHandle(fh) {
            var st = Darwin.stat()
            if Darwin.fstat(handle.fd, &st) == 0 {
                return .attr(Self.makeAttr(from: st))
            }
        }
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            var st = Darwin.stat()
            guard Darwin.lstat(resolved.path, &st) == 0 else {
                return Self.errnoError(Darwin.errno)
            }
            return .attr(Self.makeAttr(from: st))
        }
    }

    private func handleSetAttr(
        share: String,
        relPath: String,
        fh: UInt64?,
        size: UInt64?,
        mode: UInt32?,
        atimeSec: Int64?,
        atimeNsec: UInt32?,
        mtimeSec: Int64?,
        mtimeNsec: UInt32?
    ) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            let handle = fh.flatMap { lookupHandle($0) }

            if let size {
                let rc: Int32
                if let handle {
                    rc = Darwin.ftruncate(handle.fd, off_t(size))
                } else {
                    rc = Darwin.truncate(resolved.path, off_t(size))
                }
                if rc != 0 {
                    return Self.errnoError(Darwin.errno)
                }
            }

            if let mode {
                let perm = mode_t(mode & 0o7777)
                let rc: Int32
                if let handle {
                    rc = Darwin.fchmod(handle.fd, perm)
                } else {
                    rc = Darwin.chmod(resolved.path, perm)
                }
                if rc != 0 {
                    return Self.errnoError(Darwin.errno)
                }
            }

            if atimeSec != nil || mtimeSec != nil {
                var times = [timespec](repeating: timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), count: 2)
                if let aSec = atimeSec {
                    times[0] = timespec(tv_sec: Int(aSec), tv_nsec: Int(atimeNsec ?? 0))
                }
                if let mSec = mtimeSec {
                    times[1] = timespec(tv_sec: Int(mSec), tv_nsec: Int(mtimeNsec ?? 0))
                }
                let rc: Int32
                if let handle {
                    rc = Darwin.futimens(handle.fd, times)
                } else {
                    rc = Darwin.utimensat(AT_FDCWD, resolved.path, times, AT_SYMLINK_NOFOLLOW)
                }
                if rc != 0 {
                    return Self.errnoError(Darwin.errno)
                }
            }

            return handleStat(share: share, relPath: relPath, fh: fh)
        }
    }

    private func handleReadDir(share: String, relPath: String) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: true) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            guard let dir = Darwin.opendir(resolved.path) else {
                return Self.errnoError(Darwin.errno)
            }
            defer { _ = Darwin.closedir(dir) }

            var entries: [FsDirEntry] = []
            while let ent = Darwin.readdir(dir) {
                let name = withUnsafePointer(to: &ent.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." || name.isEmpty {
                    continue
                }
                let childPath = resolved.path == "/" ? "/\(name)" : "\(resolved.path)/\(name)"
                var st = Darwin.stat()
                if Darwin.lstat(childPath, &st) == 0 {
                    entries.append(FsDirEntry(name: name, attr: Self.makeAttr(from: st)))
                }
            }
            return .dirEntries(entries)
        }
    }

    private func handleOpen(
        share: String,
        relPath: String,
        read: Bool,
        write: Bool,
        truncate: Bool,
        append: Bool
    ) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: true) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if (write || truncate) && resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            var oflag: Int32 = O_CLOEXEC
            if read && write {
                oflag |= O_RDWR
            } else if write {
                oflag |= O_WRONLY
            } else {
                oflag |= O_RDONLY
            }
            if truncate { oflag |= O_TRUNC }
            if append { oflag |= O_APPEND }

            let fd = Darwin.open(resolved.path, oflag)
            if fd < 0 {
                return Self.errnoError(Darwin.errno)
            }
            var st = Darwin.stat()
            guard Darwin.fstat(fd, &st) == 0 else {
                let err = Darwin.errno
                _ = Darwin.close(fd)
                return Self.errnoError(err)
            }
            let fh = registerHandle(fd: fd, readOnly: resolved.root.readOnly)
            return .opened(fh: fh, attr: Self.makeAttr(from: st))
        }
    }

    private func handleCreate(
        share: String,
        relPath: String,
        mode: UInt32,
        read: Bool,
        write: Bool,
        exclusive: Bool,
        truncate: Bool
    ) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            // If file already exists as a symlink escaping root, reject it.
            if let existingReal = Self.canonicalPath(resolved.path),
               !Self.isContained(existingReal, within: resolved.root.canonicalRoot) {
                return .error(errno: "eacces", message: "Target symlink escapes shared folder")
            }

            var oflag: Int32 = O_CREAT | O_CLOEXEC
            if read && write {
                oflag |= O_RDWR
            } else if write {
                oflag |= O_WRONLY
            } else {
                oflag |= O_RDONLY
            }
            if exclusive { oflag |= O_EXCL }
            if truncate { oflag |= O_TRUNC }

            let perm = mode_t((mode == 0 ? 0o644 : mode) & 0o777)
            let fd = Darwin.open(resolved.path, oflag, perm)
            if fd < 0 {
                return Self.errnoError(Darwin.errno)
            }
            var st = Darwin.stat()
            guard Darwin.fstat(fd, &st) == 0 else {
                let err = Darwin.errno
                _ = Darwin.close(fd)
                return Self.errnoError(err)
            }
            let fh = registerHandle(fd: fd, readOnly: false)
            return .opened(fh: fh, attr: Self.makeAttr(from: st))
        }
    }

    private func handleRead(fh: UInt64, offset: UInt64, size: UInt32) -> FsResponse {
        guard let h = lookupHandle(fh) else {
            return .error(errno: "ebadf", message: "Invalid file handle")
        }
        let maxChunk = min(Int(size), 4 * 1024 * 1024)
        if maxChunk == 0 {
            return .data(Data())
        }
        var buffer = Data(count: maxChunk)
        let n: Int = buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return Darwin.pread(h.fd, base, maxChunk, off_t(offset))
        }
        if n < 0 {
            return Self.errnoError(Darwin.errno)
        }
        if n < maxChunk {
            buffer.removeSubrange(n..<maxChunk)
        }
        return .data(buffer)
    }

    private func handleWrite(fh: UInt64, offset: UInt64, data: Data) -> FsResponse {
        guard let h = lookupHandle(fh) else {
            return .error(errno: "ebadf", message: "Invalid file handle")
        }
        if h.readOnly {
            return .error(errno: "erofs", message: "File handle is read-only")
        }
        if data.isEmpty {
            return .written(0)
        }
        var totalWritten = 0
        let errCode: Int32 = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return EINVAL }
            while totalWritten < data.count {
                let rc = Darwin.pwrite(
                    h.fd,
                    base.advanced(by: totalWritten),
                    data.count - totalWritten,
                    off_t(offset) + off_t(totalWritten)
                )
                if rc < 0 {
                    if Darwin.errno == EINTR { continue }
                    return Darwin.errno
                }
                if rc == 0 {
                    return EIO
                }
                totalWritten += rc
            }
            return 0
        }
        if errCode != 0 {
            return Self.errnoError(errCode)
        }
        return .written(UInt32(totalWritten))
    }

    private func handleMkdir(share: String, relPath: String, mode: UInt32) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            let perm = mode_t((mode == 0 ? 0o755 : mode) & 0o777)
            if Darwin.mkdir(resolved.path, perm) != 0 {
                return Self.errnoError(Darwin.errno)
            }
            var st = Darwin.stat()
            guard Darwin.lstat(resolved.path, &st) == 0 else {
                return Self.errnoError(Darwin.errno)
            }
            return .attr(Self.makeAttr(from: st))
        }
    }

    private func handleUnlink(share: String, relPath: String) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            if resolved.path == resolved.root.canonicalRoot {
                return .error(errno: "ebusy", message: "Cannot unlink share root")
            }
            if Darwin.unlink(resolved.path) != 0 {
                return Self.errnoError(Darwin.errno)
            }
            return .ok
        }
    }

    private func handleRmdir(share: String, relPath: String) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            if resolved.path == resolved.root.canonicalRoot {
                return .error(errno: "ebusy", message: "Cannot remove share root")
            }
            if Darwin.rmdir(resolved.path) != 0 {
                return Self.errnoError(Darwin.errno)
            }
            return .ok
        }
    }

    private func handleRename(
        share: String,
        oldRelPath: String,
        newRelPath: String,
        noreplace: Bool
    ) -> FsResponse {
        let oldRes = resolvePath(share: share, relPath: oldRelPath, followFinalSymlink: false)
        let newRes = resolvePath(share: share, relPath: newRelPath, followFinalSymlink: false)
        guard case .success(let oldResolved) = oldRes else {
            if case .failure(let err) = oldRes { return err.response }
            return .error(errno: "eio", message: "Invalid source path")
        }
        guard case .success(let newResolved) = newRes else {
            if case .failure(let err) = newRes { return err.response }
            return .error(errno: "eio", message: "Invalid destination path")
        }
        if oldResolved.root.readOnly {
            return .error(errno: "erofs", message: "Shared folder is read-only")
        }
        let rc: Int32
        if noreplace {
            rc = Darwin.renamex_np(oldResolved.path, newResolved.path, UInt32(RENAME_EXCL))
        } else {
            rc = Darwin.rename(oldResolved.path, newResolved.path)
        }
        if rc != 0 {
            return Self.errnoError(Darwin.errno)
        }
        return .ok
    }

    private func handleReadlink(share: String, relPath: String) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 1)
            let len = buf.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.readlink(resolved.path, base.assumingMemoryBound(to: CChar.self), Int(MAXPATHLEN))
            }
            if len < 0 {
                return Self.errnoError(Darwin.errno)
            }
            return .linkTarget(String(decoding: buf.prefix(len), as: UTF8.self))
        }
    }

    private func handleSymlink(share: String, relPath: String, target: String) -> FsResponse {
        switch resolvePath(share: share, relPath: relPath, followFinalSymlink: false) {
        case .failure(let err):
            return err.response
        case .success(let resolved):
            if resolved.root.readOnly {
                return .error(errno: "erofs", message: "Shared folder is read-only")
            }
            if Darwin.symlink(target, resolved.path) != 0 {
                return Self.errnoError(Darwin.errno)
            }
            var st = Darwin.stat()
            guard Darwin.lstat(resolved.path, &st) == 0 else {
                return Self.errnoError(Darwin.errno)
            }
            return .attr(Self.makeAttr(from: st))
        }
    }

    private func handleStatFs(share: String?) -> FsResponse {
        let targetPath: String
        if let share, let root = shares[share] {
            targetPath = root.canonicalRoot
        } else if let first = orderedRoots.first {
            targetPath = first.canonicalRoot
        } else {
            targetPath = "/"
        }
        let bsize: UInt32 = 4096
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: targetPath) {
            let totalBytes = (attrs[.systemSize] as? NSNumber)?.uint64Value ?? (256 * 1024 * 1024 * 1024)
            let freeBytes = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value ?? (128 * 1024 * 1024 * 1024)
            let totalNodes = (attrs[.systemNodes] as? NSNumber)?.uint64Value ?? 10_000_000
            let freeNodes = (attrs[.systemFreeNodes] as? NSNumber)?.uint64Value ?? 9_000_000
            let bsize64 = UInt64(bsize)
            return .statFs(
                blocks: totalBytes / bsize64,
                bfree: freeBytes / bsize64,
                bavail: freeBytes / bsize64,
                files: totalNodes,
                ffree: freeNodes,
                bsize: bsize,
                namelen: 255
            )
        }
        return .statFs(
            blocks: 64 * 1024 * 1024,
            bfree: 32 * 1024 * 1024,
            bavail: 32 * 1024 * 1024,
            files: 1_000_000,
            ffree: 900_000,
            bsize: bsize,
            namelen: 255
        )
    }

    // MARK: - Handle & Attribute Helpers

    private func registerHandle(fd: Int32, readOnly: Bool) -> UInt64 {
        lock.lock()
        let fh = nextFH
        nextFH += 1
        handles[fh] = OpenHandle(fd: fd, readOnly: readOnly)
        lock.unlock()
        return fh
    }

    private func lookupHandle(_ fh: UInt64) -> OpenHandle? {
        lock.lock()
        let h = handles[fh]
        lock.unlock()
        return h
    }

    private static func makeAttr(from st: Darwin.stat) -> FsAttr {
        let ftype = st.st_mode & S_IFMT
        let kind: String
        switch ftype {
        case S_IFDIR: kind = "dir"
        case S_IFLNK: kind = "symlink"
        default: kind = "file"
        }
        return FsAttr(
            kind: kind,
            size: UInt64(max(0, st.st_size)),
            mode: UInt32(st.st_mode & 0o7777),
            nlink: UInt32(max(1, st.st_nlink)),
            atimeSec: Int64(st.st_atimespec.tv_sec),
            atimeNsec: UInt32(max(0, st.st_atimespec.tv_nsec)),
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: UInt32(max(0, st.st_mtimespec.tv_nsec)),
            ctimeSec: Int64(st.st_ctimespec.tv_sec),
            ctimeNsec: UInt32(max(0, st.st_ctimespec.tv_nsec))
        )
    }

    private static func errnoError(_ code: Int32) -> FsResponse {
        let name: String
        switch code {
        case ENOENT: name = "enoent"
        case EACCES: name = "eacces"
        case EEXIST: name = "eexist"
        case EROFS: name = "erofs"
        case ENOTEMPTY: name = "enotempty"
        case EISDIR: name = "eisdir"
        case ENOTDIR: name = "enotdir"
        case EINVAL: name = "einval"
        case ENOSPC: name = "enospc"
        case EXDEV: name = "exdev"
        case EPERM: name = "eperm"
        case ENAMETOOLONG: name = "enametoolong"
        case EBADF: name = "ebadf"
        case ENOSYS: name = "enosys"
        case EFBIG: name = "efbig"
        case ELOOP: name = "eloop"
        case EBUSY: name = "ebusy"
        default: name = "eio"
        }
        let msg = String(cString: Darwin.strerror(code))
        return .error(errno: name, message: msg)
    }
}
