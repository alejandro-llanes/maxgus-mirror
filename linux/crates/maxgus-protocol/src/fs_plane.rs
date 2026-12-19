//! Shared Folder / FUSE RPC wire protocol (`maxgus-mirror-fs/1`).
//!
//! Runs on a dedicated mTLS QUIC/UDP connection so heavy file transfers
//! never stall Wayland video frames, input, audio, or camera streams.

use serde::{Deserialize, Serialize};

use crate::{ProtocolError, decode_cbor_frame, encode_cbor_frame};

/// Specification of a single macOS folder exported to Linux.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsShareSpec {
    pub name: String,
    pub read_only: bool,
}

/// Initial handshake sent by macOS client on `maxgus-mirror-fs/1`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsMountConfig {
    /// Desired Linux mount path (empty = default `~/MacShared`).
    pub mount_point: String,
    pub shares: Vec<FsShareSpec>,
}

/// Mount status reply sent by Linux daemon on `maxgus-mirror-fs/1`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsMountStatus {
    pub active: bool,
    pub mount_point: String,
    pub message: String,
}

/// Portable file attributes returned by macOS for FUSE `getattr`/`lookup`/`readdir`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsAttr {
    /// `"file"`, `"dir"`, or `"symlink"`.
    pub kind: String,
    pub size: u64,
    /// POSIX permission bits (e.g. `0o644`, `0o755`).
    pub mode: u32,
    pub nlink: u32,
    pub atime_sec: i64,
    pub atime_nsec: u32,
    pub mtime_sec: i64,
    pub mtime_nsec: u32,
    pub ctime_sec: i64,
    pub ctime_nsec: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsDirEntry {
    pub name: String,
    pub attr: FsAttr,
}

/// Envelope for Linux FUSE -> macOS filesystem RPC requests.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsRequestEnvelope {
    pub req_id: u64,
    pub op: FsRequest,
}

/// Envelope for macOS -> Linux FUSE filesystem RPC responses.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsResponseEnvelope {
    pub req_id: u64,
    pub result: FsResponse,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FsRequest {
    Lookup(FsPathOp),
    GetAttr(FsGetAttrOp),
    SetAttr(FsSetAttrOp),
    ReadDir(FsPathOp),
    Open(FsOpenOp),
    Create(FsCreateOp),
    Read(FsReadOp),
    Write(FsWriteOp),
    Flush(FsHandleOp),
    Fsync(FsFsyncOp),
    Release(FsHandleOp),
    Mkdir(FsMkdirOp),
    Unlink(FsPathOp),
    Rmdir(FsPathOp),
    Rename(FsRenameOp),
    Readlink(FsPathOp),
    Symlink(FsSymlinkOp),
    StatFs(FsStatFsOp),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsPathOp {
    pub share: String,
    pub rel_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsGetAttrOp {
    pub share: String,
    pub rel_path: String,
    pub fh: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsSetAttrOp {
    pub share: String,
    pub rel_path: String,
    pub fh: Option<u64>,
    pub size: Option<u64>,
    pub mode: Option<u32>,
    pub atime_sec: Option<i64>,
    pub atime_nsec: Option<u32>,
    pub mtime_sec: Option<i64>,
    pub mtime_nsec: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsOpenOp {
    pub share: String,
    pub rel_path: String,
    pub read: bool,
    pub write: bool,
    pub truncate: bool,
    pub append: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsCreateOp {
    pub share: String,
    pub rel_path: String,
    pub mode: u32,
    pub read: bool,
    pub write: bool,
    pub exclusive: bool,
    pub truncate: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsReadOp {
    pub fh: u64,
    pub offset: u64,
    pub size: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsWriteOp {
    pub fh: u64,
    pub offset: u64,
    #[serde(with = "serde_bytes")]
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsHandleOp {
    pub fh: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsFsyncOp {
    pub fh: u64,
    pub datasync: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsMkdirOp {
    pub share: String,
    pub rel_path: String,
    pub mode: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsRenameOp {
    pub share: String,
    pub old_rel_path: String,
    pub new_rel_path: String,
    pub noreplace: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsSymlinkOp {
    pub share: String,
    pub rel_path: String,
    pub target: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsStatFsOp {
    pub share: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FsResponse {
    Ok(FsEmpty),
    Attr(FsAttr),
    DirEntries(FsDirEntries),
    Opened(FsOpened),
    Data(FsData),
    Written(FsWritten),
    LinkTarget(FsLinkTarget),
    StatFs(FsStatFs),
    Error(FsError),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsEmpty {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsDirEntries {
    pub entries: Vec<FsDirEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsOpened {
    pub fh: u64,
    pub attr: FsAttr,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsData {
    #[serde(with = "serde_bytes")]
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsWritten {
    pub bytes: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsLinkTarget {
    pub target: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsStatFs {
    pub blocks: u64,
    pub bfree: u64,
    pub bavail: u64,
    pub files: u64,
    pub ffree: u64,
    pub bsize: u32,
    pub namelen: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsError {
    /// Portable errno name (e.g. `"enoent"`, `"eacces"`, `"eexist"`, `"erofs"`, `"enotempty"`).
    pub errno: String,
    pub message: String,
}

pub fn encode_fs_mount_config(cfg: &FsMountConfig) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(cfg)
}

pub fn decode_fs_mount_config(bytes: &[u8]) -> Result<FsMountConfig, ProtocolError> {
    decode_cbor_frame(bytes)
}

pub fn encode_fs_mount_status(status: &FsMountStatus) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(status)
}

pub fn decode_fs_mount_status(bytes: &[u8]) -> Result<FsMountStatus, ProtocolError> {
    decode_cbor_frame(bytes)
}

pub fn encode_fs_request(env: &FsRequestEnvelope) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(env)
}

pub fn decode_fs_request(bytes: &[u8]) -> Result<FsRequestEnvelope, ProtocolError> {
    decode_cbor_frame(bytes)
}

pub fn encode_fs_response(env: &FsResponseEnvelope) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(env)
}

pub fn decode_fs_response(bytes: &[u8]) -> Result<FsResponseEnvelope, ProtocolError> {
    decode_cbor_frame(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_mount_config_and_status() {
        let cfg = FsMountConfig {
            mount_point: String::new(),
            shares: vec![
                FsShareSpec {
                    name: "Documents".to_string(),
                    read_only: false,
                },
                FsShareSpec {
                    name: "Reference".to_string(),
                    read_only: true,
                },
            ],
        };
        let encoded = encode_fs_mount_config(&cfg).expect("encode config");
        let decoded = decode_fs_mount_config(&encoded).expect("decode config");
        assert_eq!(cfg, decoded);

        let status = FsMountStatus {
            active: true,
            mount_point: "/home/alejandro/MacShared".to_string(),
            message: "Mounted 2 folders".to_string(),
        };
        let s_enc = encode_fs_mount_status(&status).expect("encode status");
        let s_dec = decode_fs_mount_status(&s_enc).expect("decode status");
        assert_eq!(status, s_dec);
    }

    #[test]
    fn roundtrip_fs_request_and_response() {
        let req = FsRequestEnvelope {
            req_id: 99,
            op: FsRequest::Write(FsWriteOp {
                fh: 7,
                offset: 4096,
                data: vec![0xDE, 0xAD, 0xBE, 0xEF],
            }),
        };
        let enc = encode_fs_request(&req).expect("encode req");
        let dec = decode_fs_request(&enc).expect("decode req");
        assert_eq!(req, dec);

        let resp = FsResponseEnvelope {
            req_id: 99,
            result: FsResponse::Opened(FsOpened {
                fh: 7,
                attr: FsAttr {
                    kind: "file".to_string(),
                    size: 12345,
                    mode: 0o644,
                    nlink: 1,
                    atime_sec: 1_700_000_000,
                    atime_nsec: 123,
                    mtime_sec: 1_700_000_001,
                    mtime_nsec: 456,
                    ctime_sec: 1_700_000_002,
                    ctime_nsec: 789,
                },
            }),
        };
        let r_enc = encode_fs_response(&resp).expect("encode resp");
        let r_dec = decode_fs_response(&r_enc).expect("decode resp");
        assert_eq!(resp, r_dec);
    }
}
