//! Dedicated Shared Folder FUSE3 virtual filesystem (`maxgus-mirror-fs/1`).
//!
//! Mounts selected macOS local folders at `~/MacShared/<ShareName>` on Linux using
//! pure-Rust `fuser` (`/dev/fuse` + `fusermount3`, zero root privileges and zero
//! `libfuse-devel` C build dependencies). Every POSIX operation is forwarded as a
//! CBOR-framed RPC over the dedicated mTLS QUIC/UDP connection back to macOS.

use std::collections::HashMap;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::Command as StdCommand;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use fuser::{
    BackgroundSession, FileAttr, FileType, Filesystem, MountOption, ReplyAttr, ReplyCreate,
    ReplyData, ReplyDirectory, ReplyEmpty, ReplyEntry, ReplyOpen, ReplyStatfs, ReplyWrite,
    Request, TimeOrNow,
};
use maxgus_protocol::fs_plane::{
    FsAttr, FsCreateOp, FsFsyncOp, FsGetAttrOp, FsHandleOp, FsMkdirOp, FsMountConfig,
    FsMountStatus, FsOpenOp, FsPathOp, FsReadOp, FsRenameOp, FsRequest, FsRequestEnvelope,
    FsResponse, FsResponseEnvelope, FsSetAttrOp, FsShareSpec, FsStatFsOp, FsSymlinkOp, FsWriteOp,
};
use tokio::sync::{mpsc, oneshot, watch};
use tracing::{info, warn};

use crate::TransportError;

const ATTR_TTL: Duration = Duration::from_millis(500);
const ROOT_INO: u64 = 1;

/// Returns `true` when `/dev/fuse` and `fusermount3` (or `fusermount`) are available
/// so the daemon can advertise the `"fs_fuse"` capability.
pub fn is_fuse_available() -> bool {
    if !Path::new("/dev/fuse").exists() {
        return false;
    }
    Path::new("/usr/bin/fusermount3").exists()
        || Path::new("/bin/fusermount3").exists()
        || Path::new("/usr/bin/fusermount").exists()
        || Path::new("/bin/fusermount").exists()
}

/// Resolves and validates the Linux mount directory (defaults to `$HOME/MacShared`).
pub fn resolve_mount_point(requested: &str) -> Result<PathBuf, String> {
    let home = std::env::var("HOME")
        .map(PathBuf::from)
        .map_err(|_| "HOME environment variable is not set".to_string())?;

    let trimmed = requested.trim();
    let candidate = if trimmed.is_empty() {
        home.join("MacShared")
    } else if let Some(rest) = trimmed.strip_prefix("~/") {
        home.join(rest)
    } else if trimmed == "~" {
        return Err("Cannot mount shared folders directly over $HOME".to_string());
    } else {
        PathBuf::from(trimmed)
    };

    if candidate == Path::new("/") || candidate == home {
        return Err("Mount point must be a dedicated subdirectory, not / or $HOME".to_string());
    }

    let allowed_roots = [
        home.clone(),
        PathBuf::from("/tmp"),
        std::env::var("XDG_RUNTIME_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("/run/user")),
    ];
    let is_allowed = allowed_roots.iter().any(|root| candidate.starts_with(root));
    if !is_allowed {
        return Err(format!(
            "Mount point '{}' must reside under $HOME ({}), /tmp, or $XDG_RUNTIME_DIR",
            candidate.display(),
            home.display()
        ));
    }

    Ok(candidate)
}

/// Best-effort lazy unmount of any stale FUSE mount at `mount_point`.
pub fn cleanup_stale_mount(mount_point: &Path) {
    for bin in ["fusermount3", "fusermount"] {
        if let Ok(status) = StdCommand::new(bin)
            .arg("-uz")
            .arg(mount_point)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            && status.success()
        {
            break;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct VirtualPath {
    share: String,
    /// Forward-slash relative path inside the share (`""` = share root).
    rel_path: String,
}

impl VirtualPath {
    fn child(&self, name: &str) -> Self {
        let rel_path = if self.rel_path.is_empty() {
            name.to_string()
        } else {
            format!("{}/{name}", self.rel_path)
        };
        Self {
            share: self.share.clone(),
            rel_path,
        }
    }
}

struct InodeTable {
    next_ino: u64,
    by_ino: HashMap<u64, VirtualPath>,
    by_path: HashMap<VirtualPath, u64>,
}

impl InodeTable {
    fn new(shares: &[FsShareSpec]) -> Self {
        let mut table = Self {
            next_ino: ROOT_INO + 1,
            by_ino: HashMap::new(),
            by_path: HashMap::new(),
        };
        for share in shares {
            table.get_or_insert(VirtualPath {
                share: share.name.clone(),
                rel_path: String::new(),
            });
        }
        table
    }

    fn get_or_insert(&mut self, path: VirtualPath) -> u64 {
        if let Some(&ino) = self.by_path.get(&path) {
            return ino;
        }
        let ino = self.next_ino;
        self.next_ino += 1;
        self.by_ino.insert(ino, path.clone());
        self.by_path.insert(path, ino);
        ino
    }

    fn get(&self, ino: u64) -> Option<VirtualPath> {
        self.by_ino.get(&ino).cloned()
    }

    fn remove_path(&mut self, path: &VirtualPath) {
        if let Some(ino) = self.by_path.remove(path) {
            self.by_ino.remove(&ino);
        }
    }

    fn rename_path(&mut self, old: &VirtualPath, new: &VirtualPath) {
        // If destination existed, remove its stale inode mapping.
        self.remove_path(new);

        let old_prefix = if old.rel_path.is_empty() {
            String::new()
        } else {
            format!("{}/", old.rel_path)
        };

        let affected: Vec<(u64, VirtualPath)> = self
            .by_ino
            .iter()
            .filter(|(_, vp)| {
                vp.share == old.share
                    && (vp.rel_path == old.rel_path
                        || (!old_prefix.is_empty() && vp.rel_path.starts_with(&old_prefix)))
            })
            .map(|(&ino, vp)| (ino, vp.clone()))
            .collect();

        for (ino, old_vp) in affected {
            self.by_path.remove(&old_vp);
            let new_rel = if old_vp.rel_path == old.rel_path {
                new.rel_path.clone()
            } else {
                let suffix = &old_vp.rel_path[old_prefix.len()..];
                if new.rel_path.is_empty() {
                    suffix.to_string()
                } else {
                    format!("{}/{suffix}", new.rel_path)
                }
            };
            let updated = VirtualPath {
                share: new.share.clone(),
                rel_path: new_rel,
            };
            self.by_ino.insert(ino, updated.clone());
            self.by_path.insert(updated, ino);
        }
    }
}

struct PendingRpc {
    op: FsRequest,
    reply: oneshot::Sender<Result<FsResponse, i32>>,
}

#[derive(Clone)]
struct FsRpcClient {
    tx: mpsc::UnboundedSender<PendingRpc>,
}

impl FsRpcClient {
    fn call(&self, op: FsRequest) -> Result<FsResponse, i32> {
        let (reply_tx, reply_rx) = oneshot::channel();
        self.tx
            .send(PendingRpc {
                op,
                reply: reply_tx,
            })
            .map_err(|_| libc::EIO)?;
        match reply_rx.blocking_recv() {
            Ok(Ok(FsResponse::Error(err))) => Err(parse_errno(&err.errno)),
            Ok(Ok(resp)) => Ok(resp),
            Ok(Err(errno)) => Err(errno),
            Err(_) => Err(libc::EIO),
        }
    }
}

struct MaxgusFuseFs {
    shares: Vec<FsShareSpec>,
    read_only_map: HashMap<String, bool>,
    inodes: Mutex<InodeTable>,
    rpc: FsRpcClient,
    uid: u32,
    gid: u32,
    mount_time: SystemTime,
}

impl MaxgusFuseFs {
    fn new(shares: Vec<FsShareSpec>, rpc: FsRpcClient) -> Self {
        let read_only_map = shares
            .iter()
            .map(|s| (s.name.clone(), s.read_only))
            .collect();
        let inodes = Mutex::new(InodeTable::new(&shares));
        // SAFETY: POSIX `getuid` / `getgid` are always safe to call.
        let uid = unsafe { libc::getuid() };
        let gid = unsafe { libc::getgid() };
        Self {
            shares,
            read_only_map,
            inodes,
            rpc,
            uid,
            gid,
            mount_time: SystemTime::now(),
        }
    }

    fn is_read_only(&self, share: &str) -> bool {
        self.read_only_map.get(share).copied().unwrap_or(true)
    }

    fn root_attr(&self) -> FileAttr {
        FileAttr {
            ino: ROOT_INO,
            size: 0,
            blocks: 0,
            atime: self.mount_time,
            mtime: self.mount_time,
            ctime: self.mount_time,
            crtime: self.mount_time,
            kind: FileType::Directory,
            perm: 0o555,
            nlink: 2 + self.shares.len() as u32,
            uid: self.uid,
            gid: self.gid,
            rdev: 0,
            blksize: 4096,
            flags: 0,
        }
    }

    fn to_file_attr(&self, ino: u64, attr: &FsAttr, read_only: bool) -> FileAttr {
        let kind = match attr.kind.as_str() {
            "dir" => FileType::Directory,
            "symlink" => FileType::Symlink,
            _ => FileType::RegularFile,
        };
        let mut perm = (attr.mode & 0o7777) as u16;
        if perm == 0 {
            perm = if kind == FileType::Directory {
                0o755
            } else {
                0o644
            };
        }
        if read_only {
            perm &= !0o222;
        }
        FileAttr {
            ino,
            size: attr.size,
            blocks: attr.size.div_ceil(512),
            atime: system_time_from_parts(attr.atime_sec, attr.atime_nsec),
            mtime: system_time_from_parts(attr.mtime_sec, attr.mtime_nsec),
            ctime: system_time_from_parts(attr.ctime_sec, attr.ctime_nsec),
            crtime: system_time_from_parts(attr.ctime_sec, attr.ctime_nsec),
            kind,
            perm,
            nlink: attr.nlink.max(1),
            uid: self.uid,
            gid: self.gid,
            rdev: 0,
            blksize: 4096,
            flags: 0,
        }
    }

    fn resolve_child(&self, parent: u64, name: &OsStr) -> Result<VirtualPath, i32> {
        let Some(name_str) = name.to_str() else {
            return Err(libc::EINVAL);
        };
        if name_str.is_empty() || name_str.contains('/') || name_str == "." || name_str == ".." {
            return Err(libc::EINVAL);
        }
        if parent == ROOT_INO {
            if self.shares.iter().any(|s| s.name == name_str) {
                return Ok(VirtualPath {
                    share: name_str.to_string(),
                    rel_path: String::new(),
                });
            }
            return Err(libc::ENOENT);
        }
        let guard = self.inodes.lock().map_err(|_| libc::EIO)?;
        let parent_vp = guard.get(parent).ok_or(libc::ENOENT)?;
        Ok(parent_vp.child(name_str))
    }
}

impl Filesystem for MaxgusFuseFs {
    fn lookup(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEntry) {
        let vp = match self.resolve_child(parent, name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        match self.rpc.call(FsRequest::Lookup(FsPathOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
        })) {
            Ok(FsResponse::Attr(attr)) => {
                let ro = self.is_read_only(&vp.share);
                let ino = self
                    .inodes
                    .lock()
                    .map(|mut t| t.get_or_insert(vp))
                    .unwrap_or(ROOT_INO);
                reply.entry(&ATTR_TTL, &self.to_file_attr(ino, &attr, ro), 0);
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn getattr(&mut self, _req: &Request<'_>, ino: u64, fh: Option<u64>, reply: ReplyAttr) {
        if ino == ROOT_INO {
            reply.attr(&ATTR_TTL, &self.root_attr());
            return;
        }
        let vp = match self.inodes.lock().ok().and_then(|t| t.get(ino)) {
            Some(vp) => vp,
            None => {
                reply.error(libc::ENOENT);
                return;
            }
        };
        let ro = self.is_read_only(&vp.share);
        match self.rpc.call(FsRequest::GetAttr(FsGetAttrOp {
            share: vp.share,
            rel_path: vp.rel_path,
            fh,
        })) {
            Ok(FsResponse::Attr(attr)) => {
                reply.attr(&ATTR_TTL, &self.to_file_attr(ino, &attr, ro));
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn setattr(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        mode: Option<u32>,
        _uid: Option<u32>,
        _gid: Option<u32>,
        size: Option<u64>,
        atime: Option<TimeOrNow>,
        mtime: Option<TimeOrNow>,
        _ctime: Option<SystemTime>,
        fh: Option<u64>,
        _crtime: Option<SystemTime>,
        _chgtime: Option<SystemTime>,
        _bkuptime: Option<SystemTime>,
        _flags: Option<u32>,
        reply: ReplyAttr,
    ) {
        if ino == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let vp = match self.inodes.lock().ok().and_then(|t| t.get(ino)) {
            Some(vp) => vp,
            None => {
                reply.error(libc::ENOENT);
                return;
            }
        };
        if self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }
        let (atime_sec, atime_nsec) = time_or_now_parts(atime);
        let (mtime_sec, mtime_nsec) = time_or_now_parts(mtime);

        match self.rpc.call(FsRequest::SetAttr(FsSetAttrOp {
            share: vp.share,
            rel_path: vp.rel_path,
            fh,
            size,
            mode: mode.map(|m| m & 0o7777),
            atime_sec,
            atime_nsec,
            mtime_sec,
            mtime_nsec,
        })) {
            Ok(FsResponse::Attr(attr)) => {
                reply.attr(&ATTR_TTL, &self.to_file_attr(ino, &attr, false));
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn readdir(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        _fh: u64,
        offset: i64,
        mut reply: ReplyDirectory,
    ) {
        if ino == ROOT_INO {
            let mut entries: Vec<(u64, FileType, String)> = vec![
                (ROOT_INO, FileType::Directory, ".".to_string()),
                (ROOT_INO, FileType::Directory, "..".to_string()),
            ];
            if let Ok(mut guard) = self.inodes.lock() {
                for share in &self.shares {
                    let child_ino = guard.get_or_insert(VirtualPath {
                        share: share.name.clone(),
                        rel_path: String::new(),
                    });
                    entries.push((child_ino, FileType::Directory, share.name.clone()));
                }
            }
            for (idx, (entry_ino, kind, name)) in
                entries.into_iter().enumerate().skip(offset.max(0) as usize)
            {
                if reply.add(entry_ino, (idx + 1) as i64, kind, name) {
                    break;
                }
            }
            reply.ok();
            return;
        }

        let vp = match self.inodes.lock().ok().and_then(|t| t.get(ino)) {
            Some(vp) => vp,
            None => {
                reply.error(libc::ENOENT);
                return;
            }
        };

        let remote_entries = match self.rpc.call(FsRequest::ReadDir(FsPathOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
        })) {
            Ok(FsResponse::DirEntries(list)) => list.entries,
            Ok(_) => {
                reply.error(libc::EIO);
                return;
            }
            Err(e) => {
                reply.error(e);
                return;
            }
        };

        let mut entries: Vec<(u64, FileType, String)> = vec![
            (ino, FileType::Directory, ".".to_string()),
            (ROOT_INO, FileType::Directory, "..".to_string()),
        ];

        if let Ok(mut guard) = self.inodes.lock() {
            for item in remote_entries {
                if item.name == "." || item.name == ".." || item.name.contains('/') {
                    continue;
                }
                let child_vp = vp.child(&item.name);
                let child_ino = guard.get_or_insert(child_vp);
                let kind = match item.attr.kind.as_str() {
                    "dir" => FileType::Directory,
                    "symlink" => FileType::Symlink,
                    _ => FileType::RegularFile,
                };
                entries.push((child_ino, kind, item.name));
            }
        }

        for (idx, (entry_ino, kind, name)) in
            entries.into_iter().enumerate().skip(offset.max(0) as usize)
        {
            if reply.add(entry_ino, (idx + 1) as i64, kind, name) {
                break;
            }
        }
        reply.ok();
    }

    fn open(&mut self, _req: &Request<'_>, ino: u64, flags: i32, reply: ReplyOpen) {
        if ino == ROOT_INO {
            reply.error(libc::EISDIR);
            return;
        }
        let vp = match self.inodes.lock().ok().and_then(|t| t.get(ino)) {
            Some(vp) => vp,
            None => {
                reply.error(libc::ENOENT);
                return;
            }
        };

        let acc = flags & libc::O_ACCMODE;
        let read = acc == libc::O_RDONLY || acc == libc::O_RDWR;
        let write = acc == libc::O_WRONLY || acc == libc::O_RDWR;
        let truncate = (flags & libc::O_TRUNC) != 0;
        let append = (flags & libc::O_APPEND) != 0;

        if (write || truncate) && self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }

        match self.rpc.call(FsRequest::Open(FsOpenOp {
            share: vp.share,
            rel_path: vp.rel_path,
            read,
            write,
            truncate,
            append,
        })) {
            Ok(FsResponse::Opened(opened)) => {
                reply.opened(opened.fh, 0);
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn create(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        name: &OsStr,
        mode: u32,
        umask: u32,
        flags: i32,
        reply: ReplyCreate,
    ) {
        if parent == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let vp = match self.resolve_child(parent, name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        if self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }

        let acc = flags & libc::O_ACCMODE;
        let read = acc == libc::O_RDONLY || acc == libc::O_RDWR;
        let write = acc == libc::O_WRONLY || acc == libc::O_RDWR || !read;
        let exclusive = (flags & libc::O_EXCL) != 0;
        let truncate = (flags & libc::O_TRUNC) != 0;
        let effective_mode = (mode & !umask) & 0o777;

        match self.rpc.call(FsRequest::Create(FsCreateOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
            mode: if effective_mode == 0 {
                0o644
            } else {
                effective_mode
            },
            read,
            write,
            exclusive,
            truncate,
        })) {
            Ok(FsResponse::Opened(opened)) => {
                let ino = self
                    .inodes
                    .lock()
                    .map(|mut t| t.get_or_insert(vp))
                    .unwrap_or(ROOT_INO);
                reply.created(
                    &ATTR_TTL,
                    &self.to_file_attr(ino, &opened.attr, false),
                    0,
                    opened.fh,
                    0,
                );
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn read(
        &mut self,
        _req: &Request<'_>,
        _ino: u64,
        fh: u64,
        offset: i64,
        size: u32,
        _flags: i32,
        _lock_owner: Option<u64>,
        reply: ReplyData,
    ) {
        if offset < 0 {
            reply.error(libc::EINVAL);
            return;
        }
        match self.rpc.call(FsRequest::Read(FsReadOp {
            fh,
            offset: offset as u64,
            size: size.min(4 * 1024 * 1024),
        })) {
            Ok(FsResponse::Data(data)) => reply.data(&data.data),
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn write(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        fh: u64,
        offset: i64,
        data: &[u8],
        _write_flags: u32,
        _flags: i32,
        _lock_owner: Option<u64>,
        reply: ReplyWrite,
    ) {
        if offset < 0 {
            reply.error(libc::EINVAL);
            return;
        }
        if let Some(vp) = self.inodes.lock().ok().and_then(|t| t.get(ino))
            && self.is_read_only(&vp.share)
        {
            reply.error(libc::EROFS);
            return;
        }
        match self.rpc.call(FsRequest::Write(FsWriteOp {
            fh,
            offset: offset as u64,
            data: data.to_vec(),
        })) {
            Ok(FsResponse::Written(w)) => reply.written(w.bytes),
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn flush(
        &mut self,
        _req: &Request<'_>,
        _ino: u64,
        fh: u64,
        _lock_owner: u64,
        reply: ReplyEmpty,
    ) {
        match self.rpc.call(FsRequest::Flush(FsHandleOp { fh })) {
            Ok(_) => reply.ok(),
            Err(e) => reply.error(e),
        }
    }

    fn fsync(
        &mut self,
        _req: &Request<'_>,
        _ino: u64,
        fh: u64,
        datasync: bool,
        reply: ReplyEmpty,
    ) {
        match self.rpc.call(FsRequest::Fsync(FsFsyncOp { fh, datasync })) {
            Ok(_) => reply.ok(),
            Err(e) => reply.error(e),
        }
    }

    fn release(
        &mut self,
        _req: &Request<'_>,
        _ino: u64,
        fh: u64,
        _flags: i32,
        _lock_owner: Option<u64>,
        _flush: bool,
        reply: ReplyEmpty,
    ) {
        let _ = self.rpc.call(FsRequest::Release(FsHandleOp { fh }));
        reply.ok();
    }

    fn mkdir(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        name: &OsStr,
        mode: u32,
        umask: u32,
        reply: ReplyEntry,
    ) {
        if parent == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let vp = match self.resolve_child(parent, name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        if self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }
        let effective_mode = (mode & !umask) & 0o777;
        match self.rpc.call(FsRequest::Mkdir(FsMkdirOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
            mode: if effective_mode == 0 {
                0o755
            } else {
                effective_mode
            },
        })) {
            Ok(FsResponse::Attr(attr)) => {
                let ino = self
                    .inodes
                    .lock()
                    .map(|mut t| t.get_or_insert(vp))
                    .unwrap_or(ROOT_INO);
                reply.entry(&ATTR_TTL, &self.to_file_attr(ino, &attr, false), 0);
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn unlink(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEmpty) {
        if parent == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let vp = match self.resolve_child(parent, name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        if self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }
        match self.rpc.call(FsRequest::Unlink(FsPathOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
        })) {
            Ok(_) => {
                if let Ok(mut guard) = self.inodes.lock() {
                    guard.remove_path(&vp);
                }
                reply.ok();
            }
            Err(e) => reply.error(e),
        }
    }

    fn rmdir(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEmpty) {
        if parent == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let vp = match self.resolve_child(parent, name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        if self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }
        match self.rpc.call(FsRequest::Rmdir(FsPathOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
        })) {
            Ok(_) => {
                if let Ok(mut guard) = self.inodes.lock() {
                    guard.remove_path(&vp);
                }
                reply.ok();
            }
            Err(e) => reply.error(e),
        }
    }

    fn rename(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        name: &OsStr,
        newparent: u64,
        newname: &OsStr,
        flags: u32,
        reply: ReplyEmpty,
    ) {
        if parent == ROOT_INO || newparent == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let old_vp = match self.resolve_child(parent, name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        let new_vp = match self.resolve_child(newparent, newname) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        if old_vp.share != new_vp.share {
            // Standard POSIX cross-mount error; `mv` falls back to copy+delete cleanly.
            reply.error(libc::EXDEV);
            return;
        }
        if self.is_read_only(&old_vp.share) {
            reply.error(libc::EROFS);
            return;
        }

        // Linux RENAME_NOREPLACE = 1; RENAME_EXCHANGE = 2 (unsupported -> EINVAL)
        const RENAME_NOREPLACE: u32 = 1;
        if (flags & !RENAME_NOREPLACE) != 0 {
            reply.error(libc::EINVAL);
            return;
        }
        let noreplace = (flags & RENAME_NOREPLACE) != 0;

        match self.rpc.call(FsRequest::Rename(FsRenameOp {
            share: old_vp.share.clone(),
            old_rel_path: old_vp.rel_path.clone(),
            new_rel_path: new_vp.rel_path.clone(),
            noreplace,
        })) {
            Ok(_) => {
                if let Ok(mut guard) = self.inodes.lock() {
                    guard.rename_path(&old_vp, &new_vp);
                }
                reply.ok();
            }
            Err(e) => reply.error(e),
        }
    }

    fn readlink(&mut self, _req: &Request<'_>, ino: u64, reply: ReplyData) {
        let vp = match self.inodes.lock().ok().and_then(|t| t.get(ino)) {
            Some(vp) => vp,
            None => {
                reply.error(libc::ENOENT);
                return;
            }
        };
        match self.rpc.call(FsRequest::Readlink(FsPathOp {
            share: vp.share,
            rel_path: vp.rel_path,
        })) {
            Ok(FsResponse::LinkTarget(lt)) => reply.data(lt.target.as_bytes()),
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn symlink(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        link_name: &OsStr,
        target: &Path,
        reply: ReplyEntry,
    ) {
        if parent == ROOT_INO {
            reply.error(libc::EROFS);
            return;
        }
        let vp = match self.resolve_child(parent, link_name) {
            Ok(vp) => vp,
            Err(e) => {
                reply.error(e);
                return;
            }
        };
        if self.is_read_only(&vp.share) {
            reply.error(libc::EROFS);
            return;
        }
        let Some(target_str) = target.to_str() else {
            reply.error(libc::EINVAL);
            return;
        };
        match self.rpc.call(FsRequest::Symlink(FsSymlinkOp {
            share: vp.share.clone(),
            rel_path: vp.rel_path.clone(),
            target: target_str.to_string(),
        })) {
            Ok(FsResponse::Attr(attr)) => {
                let ino = self
                    .inodes
                    .lock()
                    .map(|mut t| t.get_or_insert(vp))
                    .unwrap_or(ROOT_INO);
                reply.entry(&ATTR_TTL, &self.to_file_attr(ino, &attr, false), 0);
            }
            Ok(_) => reply.error(libc::EIO),
            Err(e) => reply.error(e),
        }
    }

    fn statfs(&mut self, _req: &Request<'_>, ino: u64, reply: ReplyStatfs) {
        let share = if ino == ROOT_INO {
            self.shares.first().map(|s| s.name.clone())
        } else {
            self.inodes.lock().ok().and_then(|t| t.get(ino)).map(|vp| vp.share)
        };
        match self.rpc.call(FsRequest::StatFs(FsStatFsOp { share })) {
            Ok(FsResponse::StatFs(st)) => {
                reply.statfs(
                    st.blocks,
                    st.bfree,
                    st.bavail,
                    st.files,
                    st.ffree,
                    st.bsize.max(4096),
                    st.namelen.max(255),
                    st.bsize.max(4096),
                );
            }
            _ => {
                // Safe fallback so apps like LibreOffice never see 0 free space.
                reply.statfs(
                    1024 * 1024 * 64,
                    1024 * 1024 * 32,
                    1024 * 1024 * 32,
                    1_000_000,
                    900_000,
                    4096,
                    255,
                    4096,
                );
            }
        }
    }

    fn access(&mut self, _req: &Request<'_>, _ino: u64, _mask: i32, reply: ReplyEmpty) {
        reply.ok();
    }
}

fn system_time_from_parts(sec: i64, nsec: u32) -> SystemTime {
    if sec >= 0 {
        UNIX_EPOCH + Duration::new(sec as u64, nsec.min(999_999_999))
    } else {
        UNIX_EPOCH
            .checked_sub(Duration::new(sec.unsigned_abs(), 0))
            .unwrap_or(UNIX_EPOCH)
    }
}

fn time_or_now_parts(t: Option<TimeOrNow>) -> (Option<i64>, Option<u32>) {
    let Some(t) = t else {
        return (None, None);
    };
    let st = match t {
        TimeOrNow::SpecificTime(st) => st,
        TimeOrNow::Now => SystemTime::now(),
    };
    match st.duration_since(UNIX_EPOCH) {
        Ok(d) => (Some(d.as_secs() as i64), Some(d.subsec_nanos())),
        Err(err) => (Some(-(err.duration().as_secs() as i64)), Some(0)),
    }
}

fn parse_errno(code: &str) -> i32 {
    match code {
        "enoent" => libc::ENOENT,
        "eacces" => libc::EACCES,
        "eexist" => libc::EEXIST,
        "erofs" => libc::EROFS,
        "enotempty" => libc::ENOTEMPTY,
        "eisdir" => libc::EISDIR,
        "enotdir" => libc::ENOTDIR,
        "einval" => libc::EINVAL,
        "enospc" => libc::ENOSPC,
        "exdev" => libc::EXDEV,
        "eperm" => libc::EPERM,
        "enametoolong" => libc::ENAMETOOLONG,
        "ebadf" => libc::EBADF,
        "enosys" => libc::ENOSYS,
        "efbig" => libc::EFBIG,
        "eloop" => libc::ELOOP,
        "ebusy" => libc::EBUSY,
        _ => libc::EIO,
    }
}

struct ActiveMountEntry {
    generation: u64,
    cancel_tx: watch::Sender<bool>,
    done_rx: watch::Receiver<bool>,
}

/// Coordinates exclusive ownership of each Linux FUSE mount point across reconnects
/// and live share reconfigurations so an outgoing connection's teardown can never
/// unmount a freshly mounted replacement connection.
#[derive(Default)]
pub struct ActiveFsMounts {
    next_gen: AtomicU64,
    mounts: tokio::sync::Mutex<HashMap<PathBuf, ActiveMountEntry>>,
}

impl ActiveFsMounts {
    pub fn new() -> Self {
        Self::default()
    }

    async fn claim(
        &self,
        mount_point: &Path,
    ) -> (u64, watch::Receiver<bool>, watch::Sender<bool>) {
        // If an earlier connection still owns this mount point, ask it to unmount
        // and wait briefly for its unmount to complete before mounting the new one.
        let prev = {
            let mut guard = self.mounts.lock().await;
            guard.remove(mount_point)
        };
        if let Some(mut old) = prev {
            let _ = old.cancel_tx.send(true);
            let _ = tokio::time::timeout(Duration::from_secs(5), async {
                while !*old.done_rx.borrow() {
                    if old.done_rx.changed().await.is_err() {
                        break;
                    }
                }
            })
            .await;
        }

        let generation = self.next_gen.fetch_add(1, Ordering::Relaxed) + 1;
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let (done_tx, done_rx) = watch::channel(false);

        self.mounts.lock().await.insert(
            mount_point.to_path_buf(),
            ActiveMountEntry {
                generation,
                cancel_tx,
                done_rx,
            },
        );
        (generation, cancel_rx, done_tx)
    }

    async fn release(&self, mount_point: &Path, generation: u64) {
        let mut guard = self.mounts.lock().await;
        if guard.get(mount_point).is_some_and(|e| e.generation == generation) {
            guard.remove(mount_point);
        }
    }
}

/// Active mounted FUSE session guard; cleanly unmounts when dropped.
struct MountedGuard {
    session: Option<BackgroundSession>,
    mount_point: PathBuf,
}

impl Drop for MountedGuard {
    fn drop(&mut self) {
        let mount_point = self.mount_point.clone();
        // Drop the fuser session first (triggers clean unmount).
        let _ = self.session.take();
        cleanup_stale_mount(&mount_point);
        info!(mount_point = %mount_point.display(), "unmounted macOS shared folders FUSE mount");
    }
}

async fn write_mount_status(
    send: &mut quinn::SendStream,
    status: FsMountStatus,
) -> Result<(), TransportError> {
    let frame = maxgus_protocol::fs_plane::encode_fs_mount_status(&status)
        .map_err(|e| TransportError::Protocol(e.to_string()))?;
    send.write_all(&frame)
        .await
        .map_err(|e| TransportError::Connection(format!("write fs status: {e}")))?;
    Ok(())
}

async fn send_error_and_close(
    conn: &quinn::Connection,
    send: &mut quinn::SendStream,
    mount_point: String,
    message: String,
) {
    warn!(%mount_point, %message, "shared-folder mount rejected");
    let _ = write_mount_status(
        send,
        FsMountStatus {
            active: false,
            mount_point,
            message,
        },
    )
    .await;
    let _ = send.finish();
    let _ = tokio::time::timeout(Duration::from_secs(2), conn.closed()).await;
}

/// Starts and runs the FUSE3 mount + QUIC RPC bridge for a connected macOS client.
pub async fn run_dedicated_fs_connection(
    conn: quinn::Connection,
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
    config: FsMountConfig,
    active_mounts: Arc<ActiveFsMounts>,
) -> Result<(), TransportError> {
    if config.shares.is_empty() {
        send_error_and_close(
            &conn,
            &mut send,
            String::new(),
            "No local folders selected to share".to_string(),
        )
        .await;
        return Ok(());
    }

    if !is_fuse_available() {
        send_error_and_close(
            &conn,
            &mut send,
            String::new(),
            "FUSE3 is unavailable on Linux (/dev/fuse or fusermount3 missing). Install `fuse3`."
                .to_string(),
        )
        .await;
        return Ok(());
    }

    let mount_point = match resolve_mount_point(&config.mount_point) {
        Ok(p) => p,
        Err(msg) => {
            send_error_and_close(&conn, &mut send, String::new(), msg).await;
            return Ok(());
        }
    };

    // Wait for any previous connection holding this mount point to cleanly unmount first.
    let (mount_gen, mut cancel_rx, done_tx) = active_mounts.claim(&mount_point).await;

    // Clean up any leftover stale mount before creating/mounting the directory.
    cleanup_stale_mount(&mount_point);
    if let Err(err) = std::fs::create_dir_all(&mount_point) {
        active_mounts.release(&mount_point, mount_gen).await;
        let _ = done_tx.send(true);
        send_error_and_close(
            &conn,
            &mut send,
            mount_point.display().to_string(),
            format!("Failed to create mount directory: {err}"),
        )
        .await;
        return Ok(());
    }

    let (rpc_tx, mut rpc_rx) = mpsc::unbounded_channel::<PendingRpc>();
    let rpc_client = FsRpcClient { tx: rpc_tx };
    let fs = MaxgusFuseFs::new(config.shares.clone(), rpc_client);

    let mount_options = vec![
        MountOption::FSName("maxgus-mirror".to_string()),
        MountOption::Subtype("maxgusfs".to_string()),
        MountOption::DefaultPermissions,
        MountOption::NoDev,
        MountOption::NoSuid,
    ];

    let bg_session = match fuser::spawn_mount2(fs, &mount_point, &mount_options) {
        Ok(session) => session,
        Err(err) => {
            active_mounts.release(&mount_point, mount_gen).await;
            let _ = done_tx.send(true);
            send_error_and_close(
                &conn,
                &mut send,
                mount_point.display().to_string(),
                format!("Failed to mount FUSE3 at {}: {err}", mount_point.display()),
            )
            .await;
            return Ok(());
        }
    };

    let guard = MountedGuard {
        session: Some(bg_session),
        mount_point: mount_point.clone(),
    };

    let share_names: Vec<&str> = config.shares.iter().map(|s| s.name.as_str()).collect();
    info!(
        mount_point = %mount_point.display(),
        shares = ?share_names,
        "mounted macOS shared folders via FUSE3"
    );

    write_mount_status(
        &mut send,
        FsMountStatus {
            active: true,
            mount_point: mount_point.display().to_string(),
            message: format!(
                "Mounted {} {} at {}",
                config.shares.len(),
                if config.shares.len() == 1 {
                    "folder"
                } else {
                    "folders"
                },
                mount_point.display()
            ),
        },
    )
    .await?;

    type PendingFsMap =
        Arc<tokio::sync::Mutex<HashMap<u64, oneshot::Sender<Result<FsResponse, i32>>>>>;
    let pending: PendingFsMap = Arc::new(tokio::sync::Mutex::new(HashMap::new()));

    let pending_for_send = Arc::clone(&pending);
    let send_task = tokio::spawn(async move {
        let mut next_req_id: u64 = 1;
        while let Some(item) = rpc_rx.recv().await {
            let req_id = next_req_id;
            next_req_id += 1;
            pending_for_send.lock().await.insert(req_id, item.reply);
            let env = FsRequestEnvelope {
                req_id,
                op: item.op,
            };
            let frame = match maxgus_protocol::fs_plane::encode_fs_request(&env) {
                Ok(f) => f,
                Err(err) => {
                    warn!(%err, "failed to encode fs request");
                    if let Some(tx) = pending_for_send.lock().await.remove(&req_id) {
                        let _ = tx.send(Err(libc::EIO));
                    }
                    continue;
                }
            };
            if let Err(err) = send.write_all(&frame).await {
                warn!(%err, "fs QUIC send stream closed");
                break;
            }
        }
        let _ = send.finish();
    });

    let pending_for_recv = Arc::clone(&pending);
    let recv_task = tokio::spawn(async move {
        loop {
            let mut hdr = [0u8; maxgus_protocol::FRAME_HEADER_LEN];
            match recv.read_exact(&mut hdr).await {
                Ok(()) => {}
                Err(quinn::ReadExactError::FinishedEarly(0)) => break,
                Err(err) => {
                    warn!(%err, "fs QUIC recv header ended");
                    break;
                }
            }
            let payload_len = u32::from_be_bytes(hdr) as usize;
            if payload_len > maxgus_protocol::MAX_FRAME_SIZE {
                warn!(payload_len, "fs response frame exceeds MAX_FRAME_SIZE");
                break;
            }
            let mut frame = vec![0u8; maxgus_protocol::FRAME_HEADER_LEN + payload_len];
            frame[..maxgus_protocol::FRAME_HEADER_LEN].copy_from_slice(&hdr);
            if let Err(err) = recv
                .read_exact(&mut frame[maxgus_protocol::FRAME_HEADER_LEN..])
                .await
            {
                warn!(%err, "fs QUIC recv body ended");
                break;
            }
            match maxgus_protocol::fs_plane::decode_fs_response(&frame) {
                Ok(FsResponseEnvelope { req_id, result }) => {
                    if let Some(tx) = pending_for_recv.lock().await.remove(&req_id) {
                        let _ = tx.send(Ok(result));
                    }
                }
                Err(err) => {
                    warn!(%err, "failed to decode fs response envelope");
                    break;
                }
            }
        }
    });

    tokio::select! {
        _ = send_task => {},
        _ = recv_task => {},
        _ = conn.closed() => {},
        _ = cancel_rx.changed() => {
            info!(mount_point = %mount_point.display(), "superseded by newer shared-folder mount");
        },
    }

    // Fail any in-flight FUSE requests BEFORE dropping the FUSE session so worker threads
    // unblock immediately and unmount never deadlocks.
    let drained: Vec<_> = pending.lock().await.drain().collect();
    for (_, tx) in drained {
        let _ = tx.send(Err(libc::EIO));
    }

    // Drop the FUSE session off the async executor thread so blocking unmount can't stall Tokio.
    let _ = tokio::task::spawn_blocking(move || {
        drop(guard);
    })
    .await;

    active_mounts.release(&mount_point, mount_gen).await;
    let _ = done_tx.send(true);

    info!("dedicated shared-folder QUIC/UDP connection closed");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inode_table_handles_directory_rename_descendants() {
        let shares = vec![FsShareSpec {
            name: "Documents".to_string(),
            read_only: false,
        }];
        let mut table = InodeTable::new(&shares);
        let dir_ino = table.get_or_insert(VirtualPath {
            share: "Documents".to_string(),
            rel_path: "old_dir".to_string(),
        });
        let file_ino = table.get_or_insert(VirtualPath {
            share: "Documents".to_string(),
            rel_path: "old_dir/budget.ods".to_string(),
        });

        table.rename_path(
            &VirtualPath {
                share: "Documents".to_string(),
                rel_path: "old_dir".to_string(),
            },
            &VirtualPath {
                share: "Documents".to_string(),
                rel_path: "new_dir".to_string(),
            },
        );

        assert_eq!(
            table.get(dir_ino).unwrap().rel_path,
            "new_dir"
        );
        assert_eq!(
            table.get(file_ino).unwrap().rel_path,
            "new_dir/budget.ods"
        );
    }
}
