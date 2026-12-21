//! Bidirectional file-clipboard bundling, chunked streaming, URI parsing, and staging.
//!
//! Two wire formats (zero ControlPlane/DataPlane schema changes):
//! 1. Single-shot (`application/x-maxgus-files`, `MXMF` v1, for total <= 4 MiB):
//!    - Magic:   `b"MXMF"` (4 bytes)
//!    - Version: `u8` (`1`)
//!    - Count:   `u32` big-endian
//!    - Repeated `Count` times:
//!      - `flags`:    `u8` (`bit 0` = directory)
//!      - `rel_len`:  `u16` big-endian
//!      - `rel_path`: UTF-8 relative path separated by `/` (no leading `/`, no `..`)
//!      - `mode`:     `u32` big-endian POSIX permission bits
//!      - `data_len`: `u64` big-endian (0 for directories)
//!      - `data`:     `[u8; data_len]`
//!
//! 2. Streaming chunked (`application/x-maxgus-files-chunk`, `MXMC` v1, for > 4 MiB up to 2 GiB):
//!    - Magic:       `b"MXMC"` (4 bytes)
//!    - Version:     `u8` (`1`)
//!    - TransferID:  `u64` big-endian (random per copy batch)
//!    - Flags:       `u8` (`bit 0` = dir, `bit 1` = first chunk of entry, `bit 2` = final chunk of transfer)
//!    - Mode:        `u32` big-endian POSIX permission bits
//!    - RelPathLen:  `u16` big-endian
//!    - RelPath:     UTF-8 relative path separated by `/`
//!    - Data:        remaining bytes in chunk (up to 4 MiB)

use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use uuid::Uuid;

pub const MIME_MAXGUS_FILES: &str = "application/x-maxgus-files";
pub const MIME_MAXGUS_FILES_CHUNK: &str = "application/x-maxgus-files-chunk";
pub const MIME_MAXGUS_STAGED_URIS: &str = "application/x-maxgus-staged-uris";

pub const MAX_CLIPBOARD_BYTES: usize = 50 * 1024 * 1024;
pub const INLINE_FILE_BUNDLE_MAX_BYTES: u64 = 4 * 1024 * 1024;
pub const CLIPBOARD_CHUNK_SIZE: usize = 4 * 1024 * 1024;
pub const MAX_STREAM_CLIPBOARD_BYTES: u64 = 2 * 1024 * 1024 * 1024;

const BUNDLE_MAGIC: &[u8; 4] = b"MXMF";
const CHUNK_MAGIC: &[u8; 4] = b"MXMC";
const FORMAT_VERSION: u8 = 1;
const MAX_BUNDLE_ENTRIES: usize = 512;
const FLAG_DIRECTORY: u8 = 1 << 0;
const FLAG_FIRST_OF_ENTRY: u8 = 1 << 1;
const FLAG_FINAL_OF_TRANSFER: u8 = 1 << 2;
const KEEP_RECENT_BATCHES: usize = 3;

static STAGE_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub struct StagedClipboardFiles {
    pub top_level_paths: Vec<PathBuf>,
    pub uri_list: Vec<u8>,
    pub gnome_copied: Vec<u8>,
    pub plain_paths: Vec<u8>,
}

struct PackedEntry {
    is_dir: bool,
    rel_path: String,
    mode: u32,
    data: Vec<u8>,
}

struct StreamPlanEntry {
    is_dir: bool,
    source_path: PathBuf,
    rel_path: String,
    mode: u32,
    size: u64,
}

/// Builds `StagedClipboardFiles` from a list of already-on-disk top-level Linux paths.
pub fn staged_files_from_paths(top_level_paths: Vec<PathBuf>) -> StagedClipboardFiles {
    let uris: Vec<String> = top_level_paths
        .iter()
        .map(|p| percent_encode_file_uri(p))
        .collect();

    let mut uri_list = String::new();
    for u in &uris {
        uri_list.push_str(u);
        uri_list.push_str("\r\n");
    }

    let mut gnome_copied = String::from("copy");
    for u in &uris {
        gnome_copied.push('\n');
        gnome_copied.push_str(u);
    }

    let plain_paths = top_level_paths
        .iter()
        .map(|p| p.to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join("\n");

    StagedClipboardFiles {
        top_level_paths,
        uri_list: uri_list.into_bytes(),
        gnome_copied: gnome_copied.into_bytes(),
        plain_paths: plain_paths.into_bytes(),
    }
}

/// Parses a `text/uri-list` or `x-special/gnome-copied-files` payload into local Linux file paths.
///
/// Returns `None` if the list is empty or contains any non-`file://` URI (e.g. `https://...`)
/// so web links fall back cleanly to plain text.
pub fn parse_file_uris(raw: &[u8], is_gnome_copied: bool) -> Option<Vec<PathBuf>> {
    let text = std::str::from_utf8(raw).ok()?;
    let mut lines = text.lines();
    if is_gnome_copied {
        let header = lines.next()?.trim();
        if header != "copy" && header != "cut" {
            return None;
        }
    }

    let mut paths = Vec::new();
    for line in lines {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let p = trimmed
            .strip_prefix("file://localhost/")
            .or_else(|| trimmed.strip_prefix("file:///"))?;
        let rest = format!("/{p}");
        let decoded = percent_decode_bytes(&rest)?;
        let os_str = std::ffi::OsStr::from_bytes(&decoded);
        paths.push(PathBuf::from(os_str));
    }

    if paths.is_empty() { None } else { Some(paths) }
}

/// Percent-encodes a local POSIX path into a `file:///...` RFC 3986 URI.
pub fn percent_encode_file_uri(path: &Path) -> String {
    let bytes = path.as_os_str().as_encoded_bytes();
    let mut out = String::with_capacity(7 + bytes.len() + 16);
    out.push_str("file://");
    for &b in bytes {
        let unreserved = b.is_ascii_alphanumeric()
            || matches!(b, b'/' | b'-' | b'.' | b'_' | b'~');
        if unreserved {
            out.push(b as char);
        } else {
            const HEX: &[u8; 16] = b"0123456789ABCDEF";
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0F) as usize] as char);
        }
    }
    out
}

fn percent_decode_bytes(input: &str) -> Option<Vec<u8>> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return None;
            }
            let hi = hex_val(bytes[i + 1])?;
            let lo = hex_val(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    Some(out)
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Streams local files/directories to `emit(mime_type, payload)`:
/// - Uses single-shot `application/x-maxgus-files` when total size <= 4 MiB.
/// - Streams 4 MiB `application/x-maxgus-files-chunk` frames directly from disk when > 4 MiB (up to 2 GiB).
pub fn stream_paths_for_clipboard<F>(
    paths: &[PathBuf],
    max_total_bytes: u64,
    chunk_size: usize,
    mut emit: F,
) -> Result<(), String>
where
    F: FnMut(String, Vec<u8>) -> Result<(), String>,
{
    if paths.is_empty() {
        return Err("no paths provided".to_string());
    }
    let chunk_cap = chunk_size.max(64 * 1024);

    let mut plan = Vec::new();
    let mut total_bytes: u64 = 9;
    let mut used_roots: HashSet<String> = HashSet::new();

    for path in paths {
        let meta = fs::symlink_metadata(path)
            .map_err(|e| format!("stat '{}': {e}", path.display()))?;
        if meta.file_type().is_symlink() {
            let target_meta = fs::metadata(path)
                .map_err(|e| format!("follow symlink '{}': {e}", path.display()))?;
            if !target_meta.is_file() {
                return Err(format!("skipping non-file symlink '{}'", path.display()));
            }
        }
        let base = path
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|n| !n.is_empty() && *n != "." && *n != "..")
            .ok_or_else(|| format!("invalid filename '{}'", path.display()))?;

        let mut root_name = base.to_string();
        let mut suffix = 2u32;
        while !used_roots.insert(root_name.clone()) {
            root_name = format!("{base}-{suffix}");
            suffix += 1;
        }

        collect_plan_entry(
            path,
            &root_name,
            &mut plan,
            &mut total_bytes,
            max_total_bytes,
            0,
        )?;
    }

    if plan.is_empty() {
        return Err("no packable files found".to_string());
    }

    // Fast path for small files/folders: single-shot MXMF v1 bundle
    if total_bytes <= INLINE_FILE_BUNDLE_MAX_BYTES && total_bytes <= chunk_cap as u64 {
        let bundle = pack_paths(paths, INLINE_FILE_BUNDLE_MAX_BYTES as usize)?;
        return emit(MIME_MAXGUS_FILES.to_string(), bundle);
    }

    // Streaming chunked path (MXMC v1): reads one chunk at a time from disk
    let uuid_bytes = *Uuid::new_v4().as_bytes();
    let mut transfer_id = u64::from_be_bytes(uuid_bytes[..8].try_into().unwrap_or([1; 8]));
    if transfer_id == 0 {
        transfer_id = 1;
    }

    let entry_count = plan.len();
    let mut read_buf = vec![0u8; chunk_cap];

    for (idx, entry) in plan.iter().enumerate() {
        let is_last_entry = idx + 1 == entry_count;
        let rel_bytes = entry.rel_path.as_bytes();
        let rel_len = u16::try_from(rel_bytes.len())
            .map_err(|_| format!("path too long: {}", entry.rel_path))?;

        if entry.is_dir {
            let mut flags = FLAG_DIRECTORY | FLAG_FIRST_OF_ENTRY;
            if is_last_entry {
                flags |= FLAG_FINAL_OF_TRANSFER;
            }
            let payload = encode_chunk(transfer_id, flags, entry.mode, rel_len, rel_bytes, &[]);
            emit(MIME_MAXGUS_FILES_CHUNK.to_string(), payload)?;
            continue;
        }

        let mut file = File::open(&entry.source_path)
            .map_err(|e| format!("open '{}': {e}", entry.source_path.display()))?;

        if entry.size == 0 {
            let mut flags = FLAG_FIRST_OF_ENTRY;
            if is_last_entry {
                flags |= FLAG_FINAL_OF_TRANSFER;
            }
            let payload = encode_chunk(transfer_id, flags, entry.mode, rel_len, rel_bytes, &[]);
            emit(MIME_MAXGUS_FILES_CHUNK.to_string(), payload)?;
            continue;
        }

        let mut remaining = entry.size;
        let mut first = true;
        while remaining > 0 {
            let to_read = (remaining as usize).min(read_buf.len());
            let mut filled = 0;
            while filled < to_read {
                let n = file
                    .read(&mut read_buf[filled..to_read])
                    .map_err(|e| format!("read '{}': {e}", entry.source_path.display()))?;
                if n == 0 {
                    break;
                }
                filled += n;
            }
            if filled == 0 {
                // File shrank before EOF; finalize cleanly if needed
                if first || is_last_entry {
                    let mut flags = if first { FLAG_FIRST_OF_ENTRY } else { 0 };
                    if is_last_entry {
                        flags |= FLAG_FINAL_OF_TRANSFER;
                    }
                    let payload =
                        encode_chunk(transfer_id, flags, entry.mode, rel_len, rel_bytes, &[]);
                    emit(MIME_MAXGUS_FILES_CHUNK.to_string(), payload)?;
                }
                break;
            }
            remaining = remaining.saturating_sub(filled as u64);
            let mut flags = if first { FLAG_FIRST_OF_ENTRY } else { 0 };
            if remaining == 0 && is_last_entry {
                flags |= FLAG_FINAL_OF_TRANSFER;
            }
            first = false;

            let payload = encode_chunk(
                transfer_id,
                flags,
                entry.mode,
                rel_len,
                rel_bytes,
                &read_buf[..filled],
            );
            emit(MIME_MAXGUS_FILES_CHUNK.to_string(), payload)?;
        }
    }

    Ok(())
}

fn encode_chunk(
    transfer_id: u64,
    flags: u8,
    mode: u32,
    rel_len: u16,
    rel_bytes: &[u8],
    data: &[u8],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(20 + rel_bytes.len() + data.len());
    out.extend_from_slice(CHUNK_MAGIC);
    out.push(FORMAT_VERSION);
    out.extend_from_slice(&transfer_id.to_be_bytes());
    out.push(flags);
    out.extend_from_slice(&mode.to_be_bytes());
    out.extend_from_slice(&rel_len.to_be_bytes());
    out.extend_from_slice(rel_bytes);
    out.extend_from_slice(data);
    out
}

fn collect_plan_entry(
    path: &Path,
    rel_path: &str,
    plan: &mut Vec<StreamPlanEntry>,
    total_bytes: &mut u64,
    max_total_bytes: u64,
    depth: usize,
) -> Result<(), String> {
    if depth > 16 {
        return Err("directory nesting limit exceeded".to_string());
    }
    if plan.len() >= MAX_BUNDLE_ENTRIES {
        return Err(format!("file count exceeds limit ({MAX_BUNDLE_ENTRIES})"));
    }

    let meta = if depth == 0 {
        fs::metadata(path)
    } else {
        fs::symlink_metadata(path)
    }
    .map_err(|e| format!("metadata '{}': {e}", path.display()))?;

    let mode = meta.permissions().mode() & 0o777;
    let entry_overhead = (1 + 2 + rel_path.len() + 4 + 8) as u64;

    if meta.is_dir() {
        *total_bytes = total_bytes
            .checked_add(entry_overhead)
            .ok_or_else(|| "size overflow".to_string())?;
        if *total_bytes > max_total_bytes {
            return Err("clipboard files exceed size limit".to_string());
        }
        plan.push(StreamPlanEntry {
            is_dir: true,
            source_path: path.to_path_buf(),
            rel_path: rel_path.to_string(),
            mode: if mode == 0 { 0o755 } else { mode },
            size: 0,
        });

        let mut children: Vec<PathBuf> = fs::read_dir(path)
            .map_err(|e| format!("read_dir '{}': {e}", path.display()))?
            .filter_map(|e| e.ok().map(|de| de.path()))
            .collect();
        children.sort();
        for child in children {
            let child_meta = match fs::symlink_metadata(&child) {
                Ok(m) => m,
                Err(_) => continue,
            };
            if child_meta.file_type().is_symlink() {
                continue;
            }
            let Some(name) = child.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let child_rel = format!("{rel_path}/{name}");
            collect_plan_entry(
                &child,
                &child_rel,
                plan,
                total_bytes,
                max_total_bytes,
                depth + 1,
            )?;
        }
        Ok(())
    } else if meta.is_file() {
        let size = meta.len();
        let needed = entry_overhead
            .checked_add(size)
            .ok_or_else(|| "size overflow".to_string())?;
        *total_bytes = total_bytes
            .checked_add(needed)
            .ok_or_else(|| "size overflow".to_string())?;
        if *total_bytes > max_total_bytes {
            return Err(format!(
                "clipboard files exceed {} MiB limit",
                max_total_bytes / (1024 * 1024)
            ));
        }
        plan.push(StreamPlanEntry {
            is_dir: false,
            source_path: path.to_path_buf(),
            rel_path: rel_path.to_string(),
            mode: if mode == 0 { 0o644 } else { mode },
            size,
        });
        Ok(())
    } else {
        Ok(())
    }
}

/// Stateful disk-streaming assembler for incoming `application/x-maxgus-files-chunk` transfers.
pub struct ClipboardChunkAssembler {
    root_override: Option<PathBuf>,
    active_transfer_id: Option<u64>,
    batch_dir: Option<PathBuf>,
    top_level_order: Vec<String>,
    top_level_seen: HashSet<String>,
    total_written: u64,
}

impl Default for ClipboardChunkAssembler {
    fn default() -> Self {
        Self::new()
    }
}

impl ClipboardChunkAssembler {
    pub fn new() -> Self {
        Self {
            root_override: None,
            active_transfer_id: None,
            batch_dir: None,
            top_level_order: Vec::new(),
            top_level_seen: HashSet::new(),
            total_written: 0,
        }
    }

    pub fn with_root(root: PathBuf) -> Self {
        Self {
            root_override: Some(root),
            ..Self::new()
        }
    }

    pub fn reset(&mut self) {
        self.active_transfer_id = None;
        self.batch_dir = None;
        self.top_level_order.clear();
        self.top_level_seen.clear();
        self.total_written = 0;
    }

    /// Ingests one `MXMC` v1 chunk. Returns `Ok(Some(staged))` when the final chunk completes.
    pub fn ingest_chunk(&mut self, chunk: &[u8]) -> Result<Option<StagedClipboardFiles>, String> {
        if chunk.len() < 20 {
            return Err("chunk truncated".to_string());
        }
        if &chunk[0..4] != CHUNK_MAGIC {
            return Err("invalid chunk magic".to_string());
        }
        if chunk[4] != FORMAT_VERSION {
            return Err(format!("unsupported chunk version {}", chunk[4]));
        }
        let transfer_id = u64::from_be_bytes(chunk[5..13].try_into().unwrap_or([0; 8]));
        let flags = chunk[13];
        let is_dir = (flags & FLAG_DIRECTORY) != 0;
        let is_first = (flags & FLAG_FIRST_OF_ENTRY) != 0;
        let is_final = (flags & FLAG_FINAL_OF_TRANSFER) != 0;
        let mode = u32::from_be_bytes(chunk[14..18].try_into().unwrap_or([0; 4]));
        let rel_len = u16::from_be_bytes([chunk[18], chunk[19]]) as usize;
        if 20 + rel_len > chunk.len() {
            return Err("chunk relative path truncated".to_string());
        }
        let rel_str = std::str::from_utf8(&chunk[20..20 + rel_len])
            .map_err(|_| "non-UTF8 relative path".to_string())?;
        let data = &chunk[20 + rel_len..];

        let rel_path = sanitize_relative_path(rel_str)?;

        if self.active_transfer_id != Some(transfer_id) {
            if let Some(old_dir) = self.batch_dir.take() {
                let _ = fs::remove_dir_all(old_dir);
            }
            self.reset();
            let batch_dir = create_staging_batch_dir(self.root_override.as_deref())?;
            self.active_transfer_id = Some(transfer_id);
            self.batch_dir = Some(batch_dir);
        }

        self.total_written = self
            .total_written
            .checked_add(data.len() as u64)
            .ok_or_else(|| "clipboard transfer overflow".to_string())?;
        if self.total_written > MAX_STREAM_CLIPBOARD_BYTES {
            self.reset();
            return Err("clipboard transfer exceeded 2 GiB limit".to_string());
        }

        let batch_dir = self
            .batch_dir
            .clone()
            .ok_or_else(|| "missing staging directory".to_string())?;

        if let Some(first) = rel_path.components().next()
            && let Some(name) = first.as_os_str().to_str()
            && self.top_level_seen.insert(name.to_string())
        {
            self.top_level_order.push(name.to_string());
        }

        let target = batch_dir.join(&rel_path);
        if is_dir {
            fs::create_dir_all(&target)
                .map_err(|e| format!("create dir '{}': {e}", target.display()))?;
            let safe_mode = (mode & 0o777) | 0o700;
            let _ = fs::set_permissions(&target, fs::Permissions::from_mode(safe_mode));
        } else {
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("create parent '{}': {e}", parent.display()))?;
            }
            let mut file = if is_first {
                File::create(&target)
                    .map_err(|e| format!("create file '{}': {e}", target.display()))?
            } else {
                OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&target)
                    .map_err(|e| format!("append file '{}': {e}", target.display()))?
            };
            if !data.is_empty() {
                file.write_all(data)
                    .map_err(|e| format!("write file '{}': {e}", target.display()))?;
            }
            if is_first {
                let safe_mode = (mode & 0o777) | 0o600;
                let _ = fs::set_permissions(&target, fs::Permissions::from_mode(safe_mode));
            }
        }

        if is_final {
            let top_paths: Vec<PathBuf> = self
                .top_level_order
                .iter()
                .map(|name| batch_dir.join(name))
                .collect();
            self.reset();
            return Ok(Some(staged_files_from_paths(top_paths)));
        }

        Ok(None)
    }
}

/// Packs one or more local files or directories into the `MXMF` v1 wire format,
/// enforcing `max_total_bytes` before buffering file data.
pub fn pack_paths(paths: &[PathBuf], max_total_bytes: usize) -> Result<Vec<u8>, String> {
    if paths.is_empty() {
        return Err("no paths provided".to_string());
    }

    let mut entries = Vec::new();
    let mut total_bytes: usize = 9;
    let mut used_roots: HashSet<String> = HashSet::new();

    for path in paths {
        let meta = fs::symlink_metadata(path)
            .map_err(|e| format!("stat '{}': {e}", path.display()))?;
        if meta.file_type().is_symlink() {
            let target_meta = fs::metadata(path)
                .map_err(|e| format!("follow symlink '{}': {e}", path.display()))?;
            if !target_meta.is_file() {
                return Err(format!("skipping non-file symlink '{}'", path.display()));
            }
        }
        let base = path
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|n| !n.is_empty() && *n != "." && *n != "..")
            .ok_or_else(|| format!("invalid filename '{}'", path.display()))?;

        let mut root_name = base.to_string();
        let mut suffix = 2u32;
        while !used_roots.insert(root_name.clone()) {
            root_name = format!("{base}-{suffix}");
            suffix += 1;
        }

        collect_entry(
            path,
            &root_name,
            &mut entries,
            &mut total_bytes,
            max_total_bytes,
            0,
        )?;
    }

    if entries.is_empty() {
        return Err("no packable files found".to_string());
    }

    let mut out = Vec::with_capacity(total_bytes);
    out.extend_from_slice(BUNDLE_MAGIC);
    out.push(FORMAT_VERSION);
    out.extend_from_slice(&(entries.len() as u32).to_be_bytes());

    for entry in entries {
        let rel_bytes = entry.rel_path.as_bytes();
        let rel_len = u16::try_from(rel_bytes.len())
            .map_err(|_| format!("path too long: {}", entry.rel_path))?;
        out.push(if entry.is_dir { FLAG_DIRECTORY } else { 0 });
        out.extend_from_slice(&rel_len.to_be_bytes());
        out.extend_from_slice(rel_bytes);
        out.extend_from_slice(&entry.mode.to_be_bytes());
        out.extend_from_slice(&(entry.data.len() as u64).to_be_bytes());
        out.extend_from_slice(&entry.data);
    }

    Ok(out)
}

fn collect_entry(
    path: &Path,
    rel_path: &str,
    entries: &mut Vec<PackedEntry>,
    total_bytes: &mut usize,
    max_total_bytes: usize,
    depth: usize,
) -> Result<(), String> {
    if depth > 16 {
        return Err("directory nesting limit exceeded".to_string());
    }
    if entries.len() >= MAX_BUNDLE_ENTRIES {
        return Err(format!("file count exceeds limit ({MAX_BUNDLE_ENTRIES})"));
    }

    let meta = if depth == 0 {
        fs::metadata(path)
    } else {
        fs::symlink_metadata(path)
    }
    .map_err(|e| format!("metadata '{}': {e}", path.display()))?;

    let mode = meta.permissions().mode() & 0o777;
    let entry_overhead = 1 + 2 + rel_path.len() + 4 + 8;

    if meta.is_dir() {
        *total_bytes = total_bytes
            .checked_add(entry_overhead)
            .ok_or_else(|| "size overflow".to_string())?;
        if *total_bytes > max_total_bytes {
            return Err("clipboard files exceed size limit".to_string());
        }
        entries.push(PackedEntry {
            is_dir: true,
            rel_path: rel_path.to_string(),
            mode: if mode == 0 { 0o755 } else { mode },
            data: Vec::new(),
        });

        let mut children: Vec<PathBuf> = fs::read_dir(path)
            .map_err(|e| format!("read_dir '{}': {e}", path.display()))?
            .filter_map(|e| e.ok().map(|de| de.path()))
            .collect();
        children.sort();
        for child in children {
            let child_meta = match fs::symlink_metadata(&child) {
                Ok(m) => m,
                Err(_) => continue,
            };
            if child_meta.file_type().is_symlink() {
                continue;
            }
            let Some(name) = child.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let child_rel = format!("{rel_path}/{name}");
            collect_entry(
                &child,
                &child_rel,
                entries,
                total_bytes,
                max_total_bytes,
                depth + 1,
            )?;
        }
        Ok(())
    } else if meta.is_file() {
        let size = usize::try_from(meta.len())
            .map_err(|_| "file size overflow".to_string())?;
        let needed = entry_overhead
            .checked_add(size)
            .ok_or_else(|| "size overflow".to_string())?;
        *total_bytes = total_bytes
            .checked_add(needed)
            .ok_or_else(|| "size overflow".to_string())?;
        if *total_bytes > max_total_bytes {
            return Err(format!(
                "clipboard files exceed {} MiB limit",
                max_total_bytes / (1024 * 1024)
            ));
        }

        let mut file = File::open(path).map_err(|e| format!("open '{}': {e}", path.display()))?;
        let mut data = Vec::with_capacity(size);
        Read::by_ref(&mut file)
            .take((size + 1) as u64)
            .read_to_end(&mut data)
            .map_err(|e| format!("read '{}': {e}", path.display()))?;
        if data.len() > size {
            return Err(format!("file '{}' grew while packing", path.display()));
        }

        entries.push(PackedEntry {
            is_dir: false,
            rel_path: rel_path.to_string(),
            mode: if mode == 0 { 0o644 } else { mode },
            data,
        });
        Ok(())
    } else {
        Ok(())
    }
}

fn create_staging_batch_dir(root_override: Option<&Path>) -> Result<PathBuf, String> {
    let root = if let Some(r) = root_override {
        r.to_path_buf()
    } else {
        let user: String = std::env::var("USER")
            .unwrap_or_else(|_| "user".to_string())
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .collect();
        let user_tag = if user.is_empty() { "user" } else { &user };
        PathBuf::from(format!("/tmp/maxgus-clipboard-{user_tag}"))
    };
    fs::create_dir_all(&root).map_err(|e| format!("create staging root: {e}"))?;
    let _ = fs::set_permissions(&root, fs::Permissions::from_mode(0o700));

    prune_old_batches(&root, KEEP_RECENT_BATCHES);

    let seq = STAGE_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let batch_dir = root.join(format!("copy-{pid}-{seq}"));
    fs::create_dir_all(&batch_dir).map_err(|e| format!("create batch dir: {e}"))?;
    let _ = fs::set_permissions(&batch_dir, fs::Permissions::from_mode(0o700));
    Ok(batch_dir)
}

/// Unpacks an `MXMF` v1 bundle into a private per-user staging directory under `/tmp`
/// and returns formatted `text/uri-list`, `x-special/gnome-copied-files`, and plain path payloads.
pub fn unpack_and_stage(bundle: &[u8]) -> Result<StagedClipboardFiles, String> {
    let batch_dir = create_staging_batch_dir(None)?;
    unpack_to_dir(bundle, &batch_dir)
}

/// Unpacks an `MXMF` v1 bundle into `batch_dir` with strict path traversal validation.
pub fn unpack_to_dir(bundle: &[u8], batch_dir: &Path) -> Result<StagedClipboardFiles, String> {
    if bundle.len() < 9 {
        return Err("bundle truncated".to_string());
    }
    if &bundle[0..4] != BUNDLE_MAGIC {
        return Err("invalid bundle magic".to_string());
    }
    if bundle[4] != FORMAT_VERSION {
        return Err(format!("unsupported bundle version {}", bundle[4]));
    }
    let count = u32::from_be_bytes([bundle[5], bundle[6], bundle[7], bundle[8]]) as usize;
    if count == 0 || count > MAX_BUNDLE_ENTRIES {
        return Err(format!("invalid entry count {count}"));
    }

    let mut pos = 9usize;
    let mut top_level_order: Vec<String> = Vec::new();
    let mut top_level_seen: HashSet<String> = HashSet::new();

    for _ in 0..count {
        if pos + 3 > bundle.len() {
            return Err("unexpected EOF reading entry header".to_string());
        }
        let flags = bundle[pos];
        let is_dir = (flags & FLAG_DIRECTORY) != 0;
        let rel_len = u16::from_be_bytes([bundle[pos + 1], bundle[pos + 2]]) as usize;
        pos += 3;

        if pos + rel_len + 12 > bundle.len() {
            return Err("unexpected EOF reading entry metadata".to_string());
        }
        let rel_str = std::str::from_utf8(&bundle[pos..pos + rel_len])
            .map_err(|_| "non-UTF8 relative path".to_string())?;
        pos += rel_len;

        let mode = u32::from_be_bytes([
            bundle[pos],
            bundle[pos + 1],
            bundle[pos + 2],
            bundle[pos + 3],
        ]);
        pos += 4;

        let data_len = u64::from_be_bytes([
            bundle[pos],
            bundle[pos + 1],
            bundle[pos + 2],
            bundle[pos + 3],
            bundle[pos + 4],
            bundle[pos + 5],
            bundle[pos + 6],
            bundle[pos + 7],
        ]) as usize;
        pos += 8;

        if pos + data_len > bundle.len() {
            return Err("unexpected EOF reading entry data".to_string());
        }
        let data = &bundle[pos..pos + data_len];
        pos += data_len;

        let rel_path = sanitize_relative_path(rel_str)?;
        if let Some(first) = rel_path.components().next()
            && let Some(name) = first.as_os_str().to_str()
            && top_level_seen.insert(name.to_string())
        {
            top_level_order.push(name.to_string());
        }

        let target = batch_dir.join(&rel_path);
        if is_dir {
            fs::create_dir_all(&target)
                .map_err(|e| format!("create dir '{}': {e}", target.display()))?;
            let safe_mode = (mode & 0o777) | 0o700;
            let _ = fs::set_permissions(&target, fs::Permissions::from_mode(safe_mode));
        } else {
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("create parent '{}': {e}", parent.display()))?;
            }
            let mut f = File::create(&target)
                .map_err(|e| format!("create file '{}': {e}", target.display()))?;
            f.write_all(data)
                .map_err(|e| format!("write file '{}': {e}", target.display()))?;
            let safe_mode = (mode & 0o777) | 0o600;
            let _ = fs::set_permissions(&target, fs::Permissions::from_mode(safe_mode));
        }
    }

    let top_level_paths: Vec<PathBuf> = top_level_order
        .into_iter()
        .map(|name| batch_dir.join(name))
        .collect();

    Ok(staged_files_from_paths(top_level_paths))
}

fn sanitize_relative_path(raw: &str) -> Result<PathBuf, String> {
    if raw.is_empty() || raw.contains('\0') || raw.contains('\\') || raw.starts_with('/') {
        return Err(format!("unsafe relative path '{raw}'"));
    }
    let mut clean = PathBuf::new();
    for comp in Path::new(raw).components() {
        match comp {
            Component::Normal(part) if !part.is_empty() => clean.push(part),
            _ => return Err(format!("unsafe path component in '{raw}'")),
        }
    }
    if clean.as_os_str().is_empty() {
        return Err("empty relative path".to_string());
    }
    Ok(clean)
}

fn prune_old_batches(root: &Path, keep: usize) {
    let Ok(rd) = fs::read_dir(root) else {
        return;
    };
    let mut dirs: Vec<(std::time::SystemTime, PathBuf)> = rd
        .filter_map(|e| e.ok())
        .filter_map(|e| {
            let p = e.path();
            let name = p.file_name()?.to_str()?;
            if !name.starts_with("copy-") {
                return None;
            }
            let modified = e.metadata().ok()?.modified().ok()?;
            Some((modified, p))
        })
        .collect();
    if dirs.len() <= keep {
        return;
    }
    dirs.sort_by_key(|(m, _)| *m);
    let remove_count = dirs.len().saturating_sub(keep);
    for (_, path) in dirs.into_iter().take(remove_count) {
        let _ = fs::remove_dir_all(path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uri_encode_decode_handles_spaces_and_utf8() {
        let p = PathBuf::from("/tmp/My Folder/résumé (final).pdf");
        let uri = percent_encode_file_uri(&p);
        assert_eq!(
            uri,
            "file:///tmp/My%20Folder/r%C3%A9sum%C3%A9%20%28final%29.pdf"
        );

        let parsed = parse_file_uris(format!("{uri}\r\n").as_bytes(), false).expect("parse");
        assert_eq!(parsed, vec![p.clone()]);

        let gnome = format!("copy\n{uri}\n");
        let parsed_gnome = parse_file_uris(gnome.as_bytes(), true).expect("parse gnome");
        assert_eq!(parsed_gnome, vec![p]);

        assert!(parse_file_uris(b"https://example.com/page\r\n", false).is_none());
    }

    #[test]
    fn pack_and_unpack_files_and_folders_roundtrip() {
        let src = std::env::temp_dir().join(format!("mxm-cb-src-{}", Uuid::new_v4()));
        let dst = std::env::temp_dir().join(format!("mxm-cb-dst-{}", Uuid::new_v4()));
        fs::create_dir_all(src.join("Sub Folder")).unwrap();
        fs::create_dir_all(&dst).unwrap();

        let f1 = src.join("hello world.txt");
        let f2 = src.join("Sub Folder/notes.md");
        fs::write(&f1, b"hello macos!").unwrap();
        fs::write(&f2, b"# Linux Notes").unwrap();

        let bundle = pack_paths(&[f1, src.join("Sub Folder")], MAX_CLIPBOARD_BYTES).unwrap();
        let staged = unpack_to_dir(&bundle, &dst).unwrap();

        assert_eq!(staged.top_level_paths.len(), 2);
        assert_eq!(
            fs::read(dst.join("hello world.txt")).unwrap(),
            b"hello macos!"
        );
        assert_eq!(
            fs::read(dst.join("Sub Folder/notes.md")).unwrap(),
            b"# Linux Notes"
        );
        let uri_str = String::from_utf8(staged.uri_list).unwrap();
        assert!(uri_str.contains("hello%20world.txt\r\n"));
        assert!(uri_str.contains("Sub%20Folder\r\n"));

        let _ = fs::remove_dir_all(src);
        let _ = fs::remove_dir_all(dst);
    }

    #[test]
    fn chunked_stream_and_assemble_handles_multi_chunk_files() {
        let src = std::env::temp_dir().join(format!("mxm-chunk-src-{}", Uuid::new_v4()));
        let dst_root = std::env::temp_dir().join(format!("mxm-chunk-dst-{}", Uuid::new_v4()));
        fs::create_dir_all(src.join("Pkg")).unwrap();

        // 200 KiB payload streamed in 64 KiB chunks -> 4 chunks for big.rpm + folder + empty file
        let big_payload: Vec<u8> = (0..200_000).map(|i| (i % 251) as u8).collect();
        let big_file = src.join("opencode-desktop-linux-x86_64.rpm");
        let empty_file = src.join("Pkg/empty.txt");
        fs::write(&big_file, &big_payload).unwrap();
        fs::write(&empty_file, b"").unwrap();

        let mut chunks: Vec<(String, Vec<u8>)> = Vec::new();
        stream_paths_for_clipboard(
            &[big_file, src.join("Pkg")],
            MAX_STREAM_CLIPBOARD_BYTES,
            64 * 1024,
            |mime, data| {
                chunks.push((mime, data));
                Ok(())
            },
        )
        .unwrap();

        assert!(chunks.len() >= 5);
        assert!(chunks.iter().all(|(m, _)| m == MIME_MAXGUS_FILES_CHUNK));

        let mut assembler = ClipboardChunkAssembler::with_root(dst_root.clone());
        let mut final_staged = None;
        for (_, data) in chunks {
            assert!(final_staged.is_none());
            final_staged = assembler.ingest_chunk(&data).unwrap();
        }
        let staged = final_staged.expect("final chunk should complete transfer");
        assert_eq!(staged.top_level_paths.len(), 2);
        assert_eq!(
            staged.top_level_paths[0].file_name().unwrap(),
            "opencode-desktop-linux-x86_64.rpm"
        );
        assert_eq!(fs::read(&staged.top_level_paths[0]).unwrap(), big_payload);
        assert_eq!(
            fs::read(staged.top_level_paths[1].join("empty.txt")).unwrap(),
            b""
        );

        let _ = fs::remove_dir_all(src);
        let _ = fs::remove_dir_all(dst_root);
    }

    #[test]
    fn rejects_path_traversal_in_bundle() {
        let mut bad = Vec::new();
        bad.extend_from_slice(BUNDLE_MAGIC);
        bad.push(FORMAT_VERSION);
        bad.extend_from_slice(&1u32.to_be_bytes());
        bad.push(0); // file
        let rel = b"../escape.txt";
        bad.extend_from_slice(&(rel.len() as u16).to_be_bytes());
        bad.extend_from_slice(rel);
        bad.extend_from_slice(&0o644u32.to_be_bytes());
        bad.extend_from_slice(&4u64.to_be_bytes());
        bad.extend_from_slice(b"evil");

        let dst = std::env::temp_dir().join(format!("mxm-cb-bad-{}", Uuid::new_v4()));
        fs::create_dir_all(&dst).unwrap();
        assert!(unpack_to_dir(&bad, &dst).is_err());
        let _ = fs::remove_dir_all(dst);
    }
}
