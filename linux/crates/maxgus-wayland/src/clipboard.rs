//! Bidirectional file-clipboard bundling, URI parsing, and staging for Maxgus-mirror.
//!
//! Wire format for MIME type `application/x-maxgus-files`:
//! - Magic:   `b"MXMF"` (4 bytes)
//! - Version: `u8` (`1`)
//! - Count:   `u32` big-endian
//! - Repeated `Count` times:
//!   - `flags`:    `u8` (`bit 0` = directory)
//!   - `rel_len`:  `u16` big-endian
//!   - `rel_path`: UTF-8 relative path separated by `/` (no leading `/`, no `..`)
//!   - `mode`:     `u32` big-endian POSIX permission bits
//!   - `data_len`: `u64` big-endian (0 for directories)
//!   - `data`:     `[u8; data_len]`

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

pub const MIME_MAXGUS_FILES: &str = "application/x-maxgus-files";
pub const MAX_CLIPBOARD_BYTES: usize = 50 * 1024 * 1024;

const BUNDLE_MAGIC: &[u8; 4] = b"MXMF";
const BUNDLE_VERSION: u8 = 1;
const MAX_BUNDLE_ENTRIES: usize = 512;
const FLAG_DIRECTORY: u8 = 1 << 0;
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
        let rest = if let Some(p) = trimmed.strip_prefix("file://localhost/") {
            format!("/{p}")
        } else if let Some(p) = trimmed.strip_prefix("file:///") {
            format!("/{p}")
        } else {
            return None;
        };
        let decoded = percent_decode_bytes(&rest)?;
        let os_str = std::ffi::OsStr::from_bytes(&decoded);
        paths.push(PathBuf::from(os_str));
    }

    if paths.is_empty() {
        None
    } else {
        Some(paths)
    }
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

/// Packs one or more local files or directories into the `MXMF` v1 wire format,
/// enforcing `max_total_bytes` before buffering file data.
pub fn pack_paths(paths: &[PathBuf], max_total_bytes: usize) -> Result<Vec<u8>, String> {
    if paths.is_empty() {
        return Err("no paths provided".to_string());
    }

    let mut entries = Vec::new();
    let mut total_bytes: usize = 9; // header size
    let mut used_roots: HashSet<String> = HashSet::new();

    for path in paths {
        let meta = fs::symlink_metadata(path)
            .map_err(|e| format!("stat '{}': {e}", path.display()))?;
        if meta.file_type().is_symlink() {
            // Follow top-level symlink only if it resolves to a regular file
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
    out.push(BUNDLE_VERSION);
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

/// Unpacks an `MXMF` v1 bundle into a private per-user staging directory under `/tmp`
/// and returns formatted `text/uri-list`, `x-special/gnome-copied-files`, and plain path payloads.
pub fn unpack_and_stage(bundle: &[u8]) -> Result<StagedClipboardFiles, String> {
    let user: String = std::env::var("USER")
        .unwrap_or_else(|_| "user".to_string())
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    let user_tag = if user.is_empty() { "user" } else { &user };
    let root = PathBuf::from(format!("/tmp/maxgus-clipboard-{user_tag}"));
    fs::create_dir_all(&root).map_err(|e| format!("create staging root: {e}"))?;
    let _ = fs::set_permissions(&root, fs::Permissions::from_mode(0o700));

    prune_old_batches(&root, KEEP_RECENT_BATCHES);

    let seq = STAGE_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let batch_dir = root.join(format!("copy-{pid}-{seq}"));
    fs::create_dir_all(&batch_dir).map_err(|e| format!("create batch dir: {e}"))?;
    let _ = fs::set_permissions(&batch_dir, fs::Permissions::from_mode(0o700));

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
    if bundle[4] != BUNDLE_VERSION {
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

    Ok(StagedClipboardFiles {
        top_level_paths,
        uri_list: uri_list.into_bytes(),
        gnome_copied: gnome_copied.into_bytes(),
        plain_paths: plain_paths.into_bytes(),
    })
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
    use uuid::Uuid;

    #[test]
    fn uri_encode_decode_handles_spaces_and_utf8() {
        let p = PathBuf::from("/tmp/My Folder/résumé (final).pdf");
        let uri = percent_encode_file_uri(&p);
        assert_eq!(uri, "file:///tmp/My%20Folder/r%C3%A9sum%C3%A9%20%28final%29.pdf");

        let parsed = parse_file_uris(format!("{uri}\r\n").as_bytes(), false).expect("parse");
        assert_eq!(parsed, vec![p.clone()]);

        let gnome = format!("copy\n{uri}\n");
        let parsed_gnome = parse_file_uris(gnome.as_bytes(), true).expect("parse gnome");
        assert_eq!(parsed_gnome, vec![p]);

        // Non-file URLs must return None so browsers' copied web links fall back to text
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
    fn rejects_path_traversal_in_bundle() {
        let mut bad = Vec::new();
        bad.extend_from_slice(BUNDLE_MAGIC);
        bad.push(BUNDLE_VERSION);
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
