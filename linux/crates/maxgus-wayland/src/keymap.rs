//! Generates a standard `evdev` + US QWERTY XKB keymap file descriptor for `wl_keyboard.keymap`.

use std::fs::OpenOptions;
use std::io::Write;
use std::os::fd::OwnedFd;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::OnceLock;

static CACHED_KEYMAP: OnceLock<Vec<u8>> = OnceLock::new();

const XKB_RMLVO_INPUT: &str = r#"xkb_keymap {
    xkb_keycodes  { include "evdev+aliases(qwerty)" };
    xkb_types     { include "complete" };
    xkb_compat    { include "complete" };
    xkb_symbols   { include "pc+us+inet(evdev)" };
    xkb_geometry  { include "pc(pc105)" };
};
"#;

/// Compiles a complete XKB keymap using `/usr/bin/xkbcomp` (cached for the daemon lifetime).
/// Returns nul-terminated bytes suitable for `wl_keyboard.keymap`.
pub fn get_xkb_keymap_bytes() -> &'static [u8] {
    CACHED_KEYMAP.get_or_init(|| {
        if let Some(mut compiled) = compile_with_xkbcomp() {
            if !compiled.ends_with(&[0]) {
                compiled.push(0);
            }
            return compiled;
        }
        // Fallback minimal textual keymap (nul-terminated)
        let mut fallback = XKB_RMLVO_INPUT.as_bytes().to_vec();
        fallback.push(0);
        fallback
    })
}

fn compile_with_xkbcomp() -> Option<Vec<u8>> {
    let mut child = Command::new("xkbcomp")
        .args(["-xkb", "-", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;

    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(XKB_RMLVO_INPUT.as_bytes());
    }

    let output = child.wait_with_output().ok()?;
    if output.status.success() && !output.stdout.is_empty() {
        Some(output.stdout)
    } else {
        None
    }
}

/// Writes the XKB keymap into a private unlinked file inside `runtime_dir` and
/// returns its `OwnedFd` and byte length for `wl_keyboard.keymap`.
pub fn create_keymap_fd(runtime_dir: &Path) -> std::io::Result<(OwnedFd, u32)> {
    let bytes = get_xkb_keymap_bytes();
    let temp_path = runtime_dir.join(format!("maxgus-keymap-{}.xkb", uuid::Uuid::new_v4().simple()));
    let mut file = OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&temp_path)?;
    // Unlink immediately so the kernel reclaims it once all FDs close.
    let _ = std::fs::remove_file(&temp_path);
    file.write_all(bytes)?;
    file.flush()?;
    Ok((OwnedFd::from(file), bytes.len() as u32))
}
