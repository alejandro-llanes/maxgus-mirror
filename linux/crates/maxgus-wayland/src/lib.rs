//! Wayland headless compositor-proxy, `systemd --user` session scopes, and `wl_shm` LZ4 compression.

pub mod audio;
pub mod camera;
pub mod clipboard;
pub mod compositor;
pub mod keymap;
pub mod session;
pub mod video;

use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Error)]
pub enum WaylandError {
    #[error("LZ4 decompression error: {0}")]
    Decompress(String),
}

/// Generates an isolated `WAYLAND_DISPLAY` socket name so spawned apps never
/// collide with a local Wayland desktop session.
pub fn allocate_display_name() -> String {
    format!("maxgus-wl-{}.sock", Uuid::new_v4().simple())
}

/// Compresses a `wl_shm` pixel damage region with LZ4 (prepended 4-byte LE uncompressed size).
pub fn compress_shm_delta(pixels: &[u8]) -> Vec<u8> {
    lz4_flex::compress_prepend_size(pixels)
}

/// Decompresses a `wl_shm` pixel damage region encoded by [`compress_shm_delta`].
pub fn decompress_shm_delta(compressed: &[u8]) -> Result<Vec<u8>, WaylandError> {
    lz4_flex::decompress_size_prepended(compressed)
        .map_err(|err| WaylandError::Decompress(err.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_names_are_unique_and_prefixed() {
        let a = allocate_display_name();
        let b = allocate_display_name();
        assert!(a.starts_with("maxgus-wl-"));
        assert!(a.ends_with(".sock"));
        assert_ne!(a, b);
    }

    #[test]
    fn shm_delta_lz4_roundtrip() {
        let pixels = vec![0xAA; 4096];
        let compressed = compress_shm_delta(&pixels);
        assert!(compressed.len() < pixels.len());
        let restored = decompress_shm_delta(&compressed).expect("decompress");
        assert_eq!(restored, pixels);
    }
}
