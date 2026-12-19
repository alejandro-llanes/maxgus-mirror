//! Virtual Linux webcam bridge (`PipeWire Video/Source` default + optional `v4l2loopback`)
//! fed from a dedicated macOS `AVFoundation` QUIC/UDP camera connection (`maxgus-mirror-camera/1`).
//!
//! Architecture:
//! - Default backend (`pipewire`): publishes `"Maxgus-mirror-MacBook-Camera"` directly into
//!   PipeWire's `Video -> Sources` graph via GStreamer `pipewiresink mode=provide` (zero root,
//!   zero kernel modules; works natively in Firefox, OBS, and Chromium/Edge with PipeWire camera).
//! - Optional `v4l2` backend: streams directly into a `v4l2loopback` `/dev/video*` device via
//!   `v4l2sink` for legacy apps that only open V4L2 device nodes.
//! - `both` backend: tees decoded frames into both PipeWire and `v4l2loopback` simultaneously
//!   (gracefully falling back to PipeWire alone if no `v4l2loopback` device is loaded).

use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};

use serde::{Deserialize, Serialize};
use tracing::{info, warn};

pub const PIPEWIRE_CAMERA_NODE_NAME: &str = "maxgus_mirror_cam";
pub const PIPEWIRE_CAMERA_DESCRIPTION: &str = "Maxgus-mirror-MacBook-Camera";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CameraBackend {
    #[default]
    PipeWire,
    V4l2,
    Both,
}

impl CameraBackend {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::PipeWire => "pipewire",
            Self::V4l2 => "v4l2",
            Self::Both => "both",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraBridgeConfig {
    #[serde(default = "default_width")]
    pub width: u32,
    #[serde(default = "default_height")]
    pub height: u32,
    #[serde(default = "default_fps")]
    pub fps: u32,
    #[serde(default)]
    pub backend: CameraBackend,
    #[serde(default)]
    pub v4l2_device: String,
}

fn default_width() -> u32 {
    1280
}

fn default_height() -> u32 {
    720
}

fn default_fps() -> u32 {
    30
}

impl Default for CameraBridgeConfig {
    fn default() -> Self {
        Self {
            width: default_width(),
            height: default_height(),
            fps: default_fps(),
            backend: CameraBackend::PipeWire,
            v4l2_device: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraBridgeStatus {
    pub active: bool,
    pub backend: String,
    pub device: String,
    pub message: String,
}

/// Checks whether `gst-launch-1.0` with `pipewiresink` is installed on this Linux host.
pub fn is_pipewire_camera_available() -> bool {
    Command::new("gst-inspect-1.0")
        .arg("pipewiresink")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Scans `/sys/class/video4linux/video*/name` for a `v4l2loopback` virtual camera device.
pub fn detect_v4l2_loopback_device() -> Option<String> {
    let entries = fs::read_dir("/sys/class/video4linux").ok()?;
    let mut candidates: Vec<(u8, String)> = Vec::new();

    for entry in entries.flatten() {
        let dev_name = entry.file_name().to_string_lossy().to_string();
        if !dev_name.starts_with("video") {
            continue;
        }
        let dev_path = format!("/dev/{dev_name}");
        if !PathBuf::from(&dev_path).exists() {
            continue;
        }
        let label = fs::read_to_string(entry.path().join("name"))
            .unwrap_or_default()
            .trim()
            .to_lowercase();
        if label.contains("maxgus") {
            candidates.push((0, dev_path));
        } else if label.contains("loopback")
            || label.contains("dummy")
            || label.contains("virtual")
            || label.contains("obs")
        {
            candidates.push((1, dev_path));
        }
    }

    candidates.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    candidates.into_iter().next().map(|(_, path)| path)
}

/// Checks whether a usable `v4l2loopback` device is currently loaded.
pub fn is_v4l2_camera_available() -> bool {
    detect_v4l2_loopback_device().is_some()
}

type FrameSlot = Arc<(Mutex<Option<Vec<u8>>>, Condvar)>;

/// Live Linux virtual camera process accepting MJPEG frames from macOS over a single-slot
/// non-blocking mailbox (so network/decoder jitter drops stale frames instead of queueing lag).
pub struct CameraBridge {
    status: CameraBridgeStatus,
    mailbox: FrameSlot,
    closed: Arc<AtomicBool>,
    child: Mutex<Option<Child>>,
}

impl CameraBridge {
    /// Starts the GStreamer virtual camera pipeline for the requested backend.
    pub fn start(cfg: &CameraBridgeConfig) -> Result<Self, String> {
        let width = cfg.width.clamp(320, 1920) & !1;
        let height = cfg.height.clamp(240, 1080) & !1;
        let fps = cfg.fps.clamp(10, 60);

        let v4l2_dev = if !cfg.v4l2_device.trim().is_empty() {
            let trimmed = cfg.v4l2_device.trim().to_string();
            if PathBuf::from(&trimmed).exists() {
                Some(trimmed)
            } else {
                None
            }
        } else {
            detect_v4l2_loopback_device()
        };

        let (effective_backend, args, device_label, note) =
            build_gst_camera_pipeline(cfg.backend, width, height, fps, v4l2_dev.as_deref())?;

        let mut child = Command::new("gst-launch-1.0")
            .args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                format!("Failed to start gst-launch-1.0 (install gstreamer1-plugins-good & pipewire-gstreamer): {e}")
            })?;

        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| "Failed to attach stdin to gst-launch-1.0".to_string())?;

        let mailbox: FrameSlot = Arc::new((Mutex::new(None), Condvar::new()));
        let closed = Arc::new(AtomicBool::new(false));
        let mb_writer = Arc::clone(&mailbox);
        let closed_writer = Arc::clone(&closed);

        std::thread::Builder::new()
            .name("maxgus-cam-in".to_string())
            .spawn(move || {
                let (lock, cv) = &*mb_writer;
                loop {
                    let frame = {
                        let mut guard = match lock.lock() {
                            Ok(g) => g,
                            Err(_) => break,
                        };
                        while guard.is_none() && !closed_writer.load(Ordering::Relaxed) {
                            guard = match cv.wait(guard) {
                                Ok(g) => g,
                                Err(_) => return,
                            };
                        }
                        if closed_writer.load(Ordering::Relaxed) {
                            break;
                        }
                        guard.take()
                    };
                    if let Some(jpeg) = frame
                        && stdin.write_all(&jpeg).is_err()
                    {
                        break;
                    }
                }
            })
            .map_err(|e| format!("Failed to spawn camera writer thread: {e}"))?;

        let status = CameraBridgeStatus {
            active: true,
            backend: effective_backend.as_str().to_string(),
            device: device_label,
            message: note,
        };
        info!(
            backend = %status.backend,
            device = %status.device,
            width,
            height,
            fps,
            "started Linux virtual camera bridge"
        );

        Ok(Self {
            status,
            mailbox,
            closed,
            child: Mutex::new(Some(child)),
        })
    }

    pub fn status(&self) -> &CameraBridgeStatus {
        &self.status
    }

    /// Replaces the pending slot with the latest JPEG frame (zero queue buildup).
    pub fn push_jpeg_frame(&self, jpeg: Vec<u8>) {
        if jpeg.len() < 4 || self.closed.load(Ordering::Relaxed) {
            return;
        }
        let (lock, cv) = &*self.mailbox;
        if let Ok(mut guard) = lock.lock() {
            *guard = Some(jpeg);
            cv.notify_one();
        }
    }

    pub fn stop(&self) {
        self.closed.store(true, Ordering::Relaxed);
        let (_, cv) = &*self.mailbox;
        cv.notify_all();
        if let Ok(mut guard) = self.child.lock()
            && let Some(mut child) = guard.take()
        {
            let _ = child.kill();
            let _ = child.wait();
            info!("stopped Linux virtual camera bridge");
        }
    }
}

impl Drop for CameraBridge {
    fn drop(&mut self) {
        self.stop();
    }
}

fn pipewire_sink_args() -> Vec<String> {
    vec![
        "pipewiresink".to_string(),
        "mode=provide".to_string(),
        "sync=false".to_string(),
        "client-name=Maxgus-mirror".to_string(),
        format!(
            "stream-properties=props,media.class=Video/Source,media.role=Camera,node.name={PIPEWIRE_CAMERA_NODE_NAME},node.description={PIPEWIRE_CAMERA_DESCRIPTION}"
        ),
    ]
}

/// Builds the `gst-launch-1.0` argument list for PipeWire (default), V4L2 loopback, or Both.
pub fn build_gst_camera_pipeline(
    requested: CameraBackend,
    width: u32,
    height: u32,
    fps: u32,
    v4l2_device: Option<&str>,
) -> Result<(CameraBackend, Vec<String>, String, String), String> {
    let mut args = vec![
        "-q".to_string(),
        "fdsrc".to_string(),
        "fd=0".to_string(),
        "!".to_string(),
        "jpegparse".to_string(),
        "!".to_string(),
        "jpegdec".to_string(),
        "!".to_string(),
        "videoconvert".to_string(),
        "!".to_string(),
        "videoscale".to_string(),
    ];

    let pw_caps = format!("video/x-raw,format=NV12,width={width},height={height}");
    let v4l2_caps = format!("video/x-raw,format=YUY2,width={width},height={height}");

    match requested {
        CameraBackend::PipeWire => {
            args.push("!".to_string());
            args.push(pw_caps);
            args.push("!".to_string());
            args.extend(pipewire_sink_args());
            Ok((
                CameraBackend::PipeWire,
                args,
                format!("{PIPEWIRE_CAMERA_DESCRIPTION} (PipeWire)"),
                format!("PipeWire virtual camera active ({width}x{height}@{fps}fps)"),
            ))
        }
        CameraBackend::V4l2 => {
            let Some(dev) = v4l2_device else {
                return Err(
                    "No v4l2loopback device found (/dev/video*). Load v4l2loopback (`sudo modprobe v4l2loopback video_nr=10 card_label=\"Maxgus-mirror MacBook Camera\" exclusive_caps=1`) or switch backend to PipeWire."
                        .to_string(),
                );
            };
            args.push("!".to_string());
            args.push(v4l2_caps);
            args.push("!".to_string());
            args.push("v4l2sink".to_string());
            args.push(format!("device={dev}"));
            args.push("sync=false".to_string());
            Ok((
                CameraBackend::V4l2,
                args,
                format!("{dev} (V4L2)"),
                format!("V4L2 virtual camera active on {dev} ({width}x{height}@{fps}fps)"),
            ))
        }
        CameraBackend::Both => {
            if let Some(dev) = v4l2_device {
                args.extend([
                    "!".to_string(),
                    "tee".to_string(),
                    "name=t".to_string(),
                    "t.".to_string(),
                    "!".to_string(),
                    "queue".to_string(),
                    "leaky=downstream".to_string(),
                    "max-size-buffers=2".to_string(),
                    "!".to_string(),
                    pw_caps,
                    "!".to_string(),
                ]);
                args.extend(pipewire_sink_args());
                args.extend([
                    "t.".to_string(),
                    "!".to_string(),
                    "queue".to_string(),
                    "leaky=downstream".to_string(),
                    "max-size-buffers=2".to_string(),
                    "!".to_string(),
                    v4l2_caps,
                    "!".to_string(),
                    "v4l2sink".to_string(),
                    format!("device={dev}"),
                    "sync=false".to_string(),
                ]);
                Ok((
                    CameraBackend::Both,
                    args,
                    format!("PipeWire + {dev}"),
                    format!("PipeWire + V4L2 ({dev}) active ({width}x{height}@{fps}fps)"),
                ))
            } else {
                warn!("Both camera backend requested but no v4l2loopback device found; using PipeWire");
                args.push("!".to_string());
                args.push(pw_caps);
                args.push("!".to_string());
                args.extend(pipewire_sink_args());
                Ok((
                    CameraBackend::PipeWire,
                    args,
                    format!("{PIPEWIRE_CAMERA_DESCRIPTION} (PipeWire)"),
                    format!(
                        "PipeWire active ({width}x{height}@{fps}fps; no v4l2loopback loaded)"
                    ),
                ))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_camera_backend_is_pipewire() {
        let cfg = CameraBridgeConfig::default();
        assert_eq!(cfg.backend, CameraBackend::PipeWire);
        assert_eq!(cfg.width, 1280);
        assert_eq!(cfg.height, 720);
        assert_eq!(cfg.fps, 30);
    }

    #[test]
    fn builds_pipewire_v4l2_and_both_pipelines() {
        let (b1, args1, _, _) =
            build_gst_camera_pipeline(CameraBackend::PipeWire, 1280, 720, 30, None)
                .expect("pipewire pipeline");
        assert_eq!(b1, CameraBackend::PipeWire);
        assert!(args1.iter().any(|a| a == "pipewiresink"));
        assert!(!args1.iter().any(|a| a == "v4l2sink"));

        let (b2, args2, _, _) =
            build_gst_camera_pipeline(CameraBackend::V4l2, 1280, 720, 30, Some("/dev/video10"))
                .expect("v4l2 pipeline");
        assert_eq!(b2, CameraBackend::V4l2);
        assert!(args2.iter().any(|a| a == "device=/dev/video10"));

        assert!(build_gst_camera_pipeline(CameraBackend::V4l2, 1280, 720, 30, None).is_err());

        let (b3, args3, _, _) =
            build_gst_camera_pipeline(CameraBackend::Both, 1280, 720, 30, Some("/dev/video10"))
                .expect("both pipeline");
        assert_eq!(b3, CameraBackend::Both);
        assert!(args3.iter().any(|a| a == "pipewiresink"));
        assert!(args3.iter().any(|a| a == "v4l2sink"));

        let (b4, args4, _, _) =
            build_gst_camera_pipeline(CameraBackend::Both, 1280, 720, 30, None)
                .expect("both fallback to pipewire");
        assert_eq!(b4, CameraBackend::PipeWire);
        assert!(args4.iter().any(|a| a == "pipewiresink"));
    }
}
