//! Low-latency non-blocking H.264 & H.265 (HEVC) video encoding pipeline for Maxgus-mirror.
//!
//! Auto-detects the fastest available encoder per codec on the Linux host:
//! - H.264: `h264_nvenc` -> `h264_vaapi` -> `libx264` (multi-threaded sliced ultrafast/zerolatency)
//! - H.265: `hevc_nvenc` -> `hevc_vaapi` -> `libx265` (multi-threaded sliced ultrafast/zerolatency)
//!
//! Key latency optimizations:
//! 1. **Non-blocking single-slot mailbox:** `push_bgra_frame()` swaps the latest BGRA frame
//!    into a single slot and returns in microseconds — the Wayland compositor thread NEVER
//!    blocks on `ffmpeg` stdin writes, eliminating multi-second input lag under heavy motion.
//! 2. **Multi-threaded slice encoding:** splits each frame across up to 4 CPU threads without
//!    frame-level lookahead delay (`bframes=0`, `rc-lookahead=0`, `sliced-threads=1`).
//! 3. **Length-framed FLV / Enhanced FLV (`hvc1`):** guarantees arbitrarily large keyframes
//!    (> 64 KiB Linux pipe buffer) are read intact via `read_exact` and converted to Annex-B
//!    Access Units for Apple `VideoToolbox` hardware decoding.

use std::io::{Read, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::Instant;

use maxgus_protocol::data_plane::{DataMessage, VideoFrame};
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    H264,
    Hevc,
}

impl VideoCodec {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::H264 => "h264",
            Self::Hevc => "hevc",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum H264EncoderKind {
    Nvenc,
    Vaapi,
    Libx264,
    Unavailable,
}

impl H264EncoderKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Nvenc => "h264_nvenc",
            Self::Vaapi => "h264_vaapi",
            Self::Libx264 => "libx264",
            Self::Unavailable => "none",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HevcEncoderKind {
    Nvenc,
    Vaapi,
    Libx265,
    Unavailable,
}

impl HevcEncoderKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Nvenc => "hevc_nvenc",
            Self::Vaapi => "hevc_vaapi",
            Self::Libx265 => "libx265",
            Self::Unavailable => "none",
        }
    }
}

struct ProbedHostMedia {
    h264: H264EncoderKind,
    hevc: HevcEncoderKind,
}

static PROBED_MEDIA: OnceLock<ProbedHostMedia> = OnceLock::new();

fn probe_host_media() -> &'static ProbedHostMedia {
    PROBED_MEDIA.get_or_init(|| {
        let Ok(out) = Command::new("ffmpeg")
            .args(["-hide_banner", "-encoders"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
        else {
            return ProbedHostMedia {
                h264: H264EncoderKind::Unavailable,
                hevc: HevcEncoderKind::Unavailable,
            };
        };
        if !out.status.success() {
            return ProbedHostMedia {
                h264: H264EncoderKind::Unavailable,
                hevc: HevcEncoderKind::Unavailable,
            };
        }
        let encoders = String::from_utf8_lossy(&out.stdout);

        let has_nvenc = Command::new("nvidia-smi")
            .arg("-L")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success());

        let has_vaapi = Path::new("/dev/dri/renderD128").exists()
            && Command::new("vainfo")
                .args(["--display", "drm", "--device", "/dev/dri/renderD128"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success());

        let h264 = if has_nvenc && encoders.contains("h264_nvenc") {
            info!("selected H.264 encoder: h264_nvenc (GPU hardware)");
            H264EncoderKind::Nvenc
        } else if has_vaapi && encoders.contains("h264_vaapi") {
            info!("selected H.264 encoder: h264_vaapi (GPU hardware)");
            H264EncoderKind::Vaapi
        } else if encoders.contains("libx264") {
            info!("selected H.264 encoder: libx264 (multi-threaded sliced zerolatency)");
            H264EncoderKind::Libx264
        } else {
            H264EncoderKind::Unavailable
        };

        let hevc = if has_nvenc && encoders.contains("hevc_nvenc") {
            info!("selected H.265/HEVC encoder: hevc_nvenc (GPU hardware)");
            HevcEncoderKind::Nvenc
        } else if has_vaapi && encoders.contains("hevc_vaapi") {
            info!("selected H.265/HEVC encoder: hevc_vaapi (GPU hardware)");
            HevcEncoderKind::Vaapi
        } else if encoders.contains("libx265") {
            info!("selected H.265/HEVC encoder: libx265 (multi-threaded sliced zerolatency)");
            HevcEncoderKind::Libx265
        } else {
            HevcEncoderKind::Unavailable
        };

        ProbedHostMedia { h264, hevc }
    })
}

/// Probes the Linux host once and caches the best available H.264 encoder.
pub fn detect_best_h264_encoder() -> H264EncoderKind {
    probe_host_media().h264
}

/// Probes the Linux host once and caches the best available H.265/HEVC encoder.
pub fn detect_best_hevc_encoder() -> HevcEncoderKind {
    probe_host_media().hevc
}

/// Computes optimal encoding dimensions `(enc_w, enc_h, out_scale, downsample_2x)` so
/// ultra-high 4K/5K Retina surfaces (> 2560x1440) encode at smooth 60 fps while preserving
/// crisp native Retina resolution up to 2560x1440 and exact logical dimensions on macOS.
pub fn compute_video_dimensions(cw: u32, ch: u32, scale: u32) -> (u32, u32, u32, bool) {
    if scale >= 2 && (cw > 2560 || ch > 1440) {
        let enc_w = ((cw / 2) & !1).max(2);
        let enc_h = ((ch / 2) & !1).max(2);
        let out_scale = (scale / 2).max(1);
        (enc_w, enc_h, out_scale, true)
    } else {
        let enc_w = (cw & !1).max(2);
        let enc_h = (ch & !1).max(2);
        (enc_w, enc_h, scale.max(1), false)
    }
}

/// High-quality 2x2 box-filtered BGRA downscaler (averages all 4 source pixels per output
/// pixel to eliminate shimmering and aliasing on text and video).
pub fn downsample_bgra_2x(
    src: &[u8],
    src_w: u32,
    src_h: u32,
    dst_w: u32,
    dst_h: u32,
) -> Vec<u8> {
    let mut out = vec![0u8; (dst_w as usize) * (dst_h as usize) * 4];
    let sw = src_w as usize;
    let sh = src_h as usize;
    let dw = dst_w as usize;
    let dh = dst_h as usize;
    let max_x = sw.saturating_sub(1);
    let max_y = sh.saturating_sub(1);

    for y in 0..dh {
        let y0 = (y * 2).min(max_y);
        let y1 = (y0 + 1).min(max_y);
        let row0 = y0 * sw * 4;
        let row1 = y1 * sw * 4;
        let dst_row = y * dw * 4;
        for x in 0..dw {
            let x0 = (x * 2).min(max_x);
            let x1 = (x0 + 1).min(max_x);
            let p00 = row0 + x0 * 4;
            let p10 = row0 + x1 * 4;
            let p01 = row1 + x0 * 4;
            let p11 = row1 + x1 * 4;
            let d = dst_row + x * 4;
            if p11 + 4 <= src.len() {
                for c in 0..4 {
                    let sum = u16::from(src[p00 + c])
                        + u16::from(src[p10 + c])
                        + u16::from(src[p01 + c])
                        + u16::from(src[p11 + c]);
                    out[d + c] = ((sum + 2) >> 2) as u8;
                }
            }
        }
    }
    out
}

/// Persistent non-blocking per-surface H.264 / HEVC encoder subprocess.
type FrameMailbox = Arc<(Mutex<Option<(Vec<u8>, u64)>>, Condvar)>;

pub struct SurfaceVideoEncoder {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
    pub codec: VideoCodec,
    pub encoder_name: String,
    mailbox: FrameMailbox,
    closed: Arc<AtomicBool>,
    child: Child,
}

impl SurfaceVideoEncoder {
    /// Spawns a persistent low-latency `ffmpeg` H.264 or HEVC encoder for `(width, height)`
    /// (both must be even and >= 2) and relays complete Annex-B Access Units to `outgoing`.
    pub fn start(
        surface_id: u32,
        width: u32,
        height: u32,
        scale: u32,
        codec: VideoCodec,
        start_time: Instant,
        outgoing: mpsc::Sender<DataMessage>,
    ) -> std::io::Result<Self> {
        let enc_w = (width & !1).max(2);
        let enc_h = (height & !1).max(2);
        let threads = std::thread::available_parallelism()
            .map(|n| n.get().clamp(2, 6))
            .unwrap_or(4);
        let threads_str = threads.to_string();

        let mut cmd = Command::new("ffmpeg");
        cmd.args([
            "-hide_banner",
            "-loglevel",
            "error",
            "-probesize",
            "32",
            "-analyzeduration",
            "0",
            "-fflags",
            "nobuffer",
            "-flags",
            "low_delay",
            "-f",
            "rawvideo",
            "-pixel_format",
            "bgra",
            "-video_size",
            &format!("{enc_w}x{enc_h}"),
            "-framerate",
            "60",
            "-i",
            "pipe:0",
            "-threads",
            &threads_str,
        ]);

        let encoder_name: String;
        match codec {
            VideoCodec::H264 => {
                let kind = detect_best_h264_encoder();
                if kind == H264EncoderKind::Unavailable {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::NotFound,
                        "no H.264 encoder available via ffmpeg",
                    ));
                }
                encoder_name = kind.as_str().to_string();
                match kind {
                    H264EncoderKind::Nvenc => {
                        cmd.args([
                            "-vf",
                            "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
                            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                            "-c:v", "h264_nvenc", "-preset", "p2", "-tune", "ull", "-zerolatency",
                            "1", "-bf", "0", "-g", "60", "-b:v", "18M", "-maxrate", "25M", "-bufsize", "10M",
                        ]);
                    }
                    H264EncoderKind::Vaapi => {
                        cmd.args([
                            "-vaapi_device",
                            "/dev/dri/renderD128",
                            "-vf",
                            "scale=out_color_matrix=bt709:out_range=tv,format=nv12,hwupload",
                            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                            "-c:v",
                            "h264_vaapi",
                            "-bf",
                            "0",
                            "-g",
                            "60",
                            "-b:v",
                            "18M",
                        ]);
                    }
                    H264EncoderKind::Libx264 => {
                        let x264_params = format!(
                            "rc-lookahead=0:sync-lookahead=0:bframes=0:threads={threads}:sliced-threads=1"
                        );
                        cmd.args([
                            "-vf",
                            "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
                            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                            "-c:v",
                            "libx264",
                            "-preset",
                            "veryfast",
                            "-tune",
                            "zerolatency",
                            "-profile:v",
                            "high",
                            "-bf",
                            "0",
                            "-g",
                            "60",
                            "-crf",
                            "17",
                            "-maxrate",
                            "25M",
                            "-bufsize",
                            "10M",
                            "-x264-params",
                            &x264_params,
                        ]);
                    }
                    H264EncoderKind::Unavailable => unreachable!(),
                }
            }
            VideoCodec::Hevc => {
                let kind = detect_best_hevc_encoder();
                if kind == HevcEncoderKind::Unavailable {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::NotFound,
                        "no H.265/HEVC encoder available via ffmpeg",
                    ));
                }
                encoder_name = kind.as_str().to_string();
                match kind {
                    HevcEncoderKind::Nvenc => {
                        cmd.args([
                            "-vf",
                            "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
                            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                            "-c:v", "hevc_nvenc", "-preset", "p2", "-tune", "ull", "-zerolatency",
                            "1", "-bf", "0", "-g", "60", "-b:v", "14M", "-maxrate", "20M", "-bufsize", "8M",
                        ]);
                    }
                    HevcEncoderKind::Vaapi => {
                        cmd.args([
                            "-vaapi_device",
                            "/dev/dri/renderD128",
                            "-vf",
                            "scale=out_color_matrix=bt709:out_range=tv,format=nv12,hwupload",
                            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                            "-c:v",
                            "hevc_vaapi",
                            "-bf",
                            "0",
                            "-g",
                            "60",
                            "-b:v",
                            "14M",
                        ]);
                    }
                    HevcEncoderKind::Libx265 => {
                        let slices = threads.min(4);
                        let x265_params = format!(
                            "log-level=error:bframes=0:rc-lookahead=0:scenecut=0:b-adapt=0:aq-mode=2:vbv-maxrate=20000:vbv-bufsize=8000:pools={threads}:frame-threads=1:slices={slices}:repeat-headers=1"
                        );
                        cmd.args([
                            "-vf",
                            "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
                            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                            "-c:v",
                            "libx265",
                            "-preset",
                            "superfast",
                            "-tune",
                            "zerolatency",
                            "-bf",
                            "0",
                            "-g",
                            "60",
                            "-crf",
                            "18",
                            "-x265-params",
                            &x265_params,
                        ]);
                    }
                    HevcEncoderKind::Unavailable => unreachable!(),
                }
            }
        }

        cmd.args([
            "-fps_mode",
            "passthrough",
            "-flush_packets",
            "1",
            "-f",
            "flv",
            "pipe:1",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());

        let mut child = cmd.spawn()?;
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| std::io::Error::other("missing ffmpeg stdin"))?;
        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| std::io::Error::other("missing ffmpeg stdout"))?;

        let latest_pts_ms = Arc::new(AtomicU64::new(0));
        let pts_writer = Arc::clone(&latest_pts_ms);
        let pts_reader = Arc::clone(&latest_pts_ms);
        let mailbox: FrameMailbox = Arc::new((Mutex::new(None), Condvar::new()));
        let mailbox_writer = Arc::clone(&mailbox);
        let closed = Arc::new(AtomicBool::new(false));
        let closed_writer = Arc::clone(&closed);
        let closed_reader = Arc::clone(&closed);

        // Writer thread: pulls the LATEST BGRA frame from the single-slot mailbox and writes
        // it to ffmpeg stdin without ever blocking the Wayland compositor/input loop.
        std::thread::Builder::new()
            .name(format!("vid-in-s{surface_id}"))
            .spawn(move || {
                let mut pushed_frames = 0u64;
                loop {
                    let next = {
                        let (lock, cvar) = &*mailbox_writer;
                        let mut guard = match lock.lock() {
                            Ok(g) => g,
                            Err(_) => break,
                        };
                        while guard.is_none() && !closed_writer.load(Ordering::Relaxed) {
                            guard = match cvar.wait(guard) {
                                Ok(g) => g,
                                Err(_) => return,
                            };
                        }
                        if closed_writer.load(Ordering::Relaxed) {
                            break;
                        }
                        guard.take()
                    };
                    let Some((pixels, pts_ms)) = next else {
                        continue;
                    };
                    pts_writer.store(pts_ms, Ordering::Relaxed);
                    if stdin.write_all(&pixels).is_err() {
                        closed_writer.store(true, Ordering::Relaxed);
                        break;
                    }
                    // On frame 0, prime ffmpeg's rawvideo demuxer / encoder pipeline so idle GUI
                    // windows flush their initial IDR keyframe immediately with zero stall
                    // (H.264 needs 1 prime copy; libx265 needs 2).
                    if pushed_frames == 0 {
                        let prime_copies = if codec == VideoCodec::Hevc { 2 } else { 1 };
                        for _ in 0..prime_copies {
                            if stdin.write_all(&pixels).is_err() {
                                closed_writer.store(true, Ordering::Relaxed);
                                break;
                            }
                        }
                        if closed_writer.load(Ordering::Relaxed) {
                            break;
                        }
                    }
                    pushed_frames += 1;
                    if stdin.flush().is_err() {
                        closed_writer.store(true, Ordering::Relaxed);
                        break;
                    }
                }
            })?;

        let encoder_name_reader = encoder_name.clone();
        let codec_str = codec.as_str().to_string();

        // Reader thread: reads complete length-framed FLV / Enhanced FLV tags and emits Annex-B AUs.
        std::thread::Builder::new()
            .name(format!("vid-out-s{surface_id}"))
            .spawn(move || {
                // Skip 9-byte FLV header + 4-byte PreviousTagSize0
                let mut flv_header = [0u8; 13];
                if stdout.read_exact(&mut flv_header).is_err() {
                    closed_reader.store(true, Ordering::Relaxed);
                    return;
                }

                let mut param_sets_annex_b: Vec<u8> = Vec::new();
                let mut nal_len_size: usize = 4;

                loop {
                    let mut tag_hdr = [0u8; 11];
                    if stdout.read_exact(&mut tag_hdr).is_err() {
                        break;
                    }
                    let tag_type = tag_hdr[0];
                    let data_size = ((tag_hdr[1] as usize) << 16)
                        | ((tag_hdr[2] as usize) << 8)
                        | (tag_hdr[3] as usize);

                    let mut body = vec![0u8; data_size];
                    if stdout.read_exact(&mut body).is_err() {
                        break;
                    }
                    let mut prev_tag_size = [0u8; 4];
                    if stdout.read_exact(&mut prev_tag_size).is_err() {
                        break;
                    }

                    // TagType 9 = Video
                    if tag_type != 9 || body.len() < 5 {
                        continue;
                    }

                    let is_ex_header = (body[0] & 0x80) != 0;
                    if !is_ex_header {
                        // Legacy FLV: CodecID 7 = AVC/H.264
                        if (body[0] & 0x0F) != 7 {
                            continue;
                        }
                        let frame_type = (body[0] >> 4) & 0x0F; // 1 = keyframe
                        let avc_packet_type = body[1]; // 0 = AVCC config, 1 = NALUs

                        if avc_packet_type == 0 {
                            if let Some((len_size, annex_b)) = parse_avcc_config(&body[5..]) {
                                nal_len_size = len_size;
                                param_sets_annex_b = annex_b;
                            }
                        } else if avc_packet_type == 1 {
                            let keyframe = frame_type == 1;
                            let mut au =
                                Vec::with_capacity(param_sets_annex_b.len() + body.len() + 16);
                            if keyframe {
                                au.extend_from_slice(&param_sets_annex_b);
                            }
                            if append_avcc_nalus_as_annex_b(&body[5..], nal_len_size, &mut au) {
                                emit_video_frame(
                                    &outgoing,
                                    &pts_reader,
                                    start_time,
                                    surface_id,
                                    enc_w,
                                    enc_h,
                                    scale,
                                    &codec_str,
                                    &encoder_name_reader,
                                    keyframe,
                                    au,
                                );
                            } else {
                                warn!("failed to parse AVCC NALU packet from ffmpeg FLV stream");
                            }
                        }
                    } else {
                        // Enhanced FLV: FourCC "hvc1" (HEVC / H.265)
                        if &body[1..5] != b"hvc1" {
                            continue;
                        }
                        let frame_type = (body[0] >> 4) & 0x07; // 1 = keyframe
                        let packet_type = body[0] & 0x0F;

                        match packet_type {
                            0 => {
                                // SequenceStart -> HEVCDecoderConfigurationRecord (hvcC)
                                if let Some((len_size, annex_b)) = parse_hvcc_config(&body[5..]) {
                                    nal_len_size = len_size;
                                    param_sets_annex_b = annex_b;
                                }
                            }
                            1 | 3 => {
                                // 1 = CodedFrames (3-byte composition time offset before NALUs)
                                // 3 = CodedFramesX (NALUs immediately after 5-byte ExHeader)
                                let nalu_offset = if packet_type == 1 { 8 } else { 5 };
                                if body.len() <= nalu_offset {
                                    continue;
                                }
                                let keyframe = frame_type == 1;
                                let mut au =
                                    Vec::with_capacity(param_sets_annex_b.len() + body.len() + 16);
                                if keyframe {
                                    au.extend_from_slice(&param_sets_annex_b);
                                }
                                if append_avcc_nalus_as_annex_b(
                                    &body[nalu_offset..],
                                    nal_len_size,
                                    &mut au,
                                ) {
                                    emit_video_frame(
                                        &outgoing,
                                        &pts_reader,
                                        start_time,
                                        surface_id,
                                        enc_w,
                                        enc_h,
                                        scale,
                                        &codec_str,
                                        &encoder_name_reader,
                                        keyframe,
                                        au,
                                    );
                                } else {
                                    warn!("failed to parse HVCC NALU packet from ffmpeg Enhanced FLV stream");
                                }
                            }
                            _ => {}
                        }
                    }
                }
                closed_reader.store(true, Ordering::Relaxed);
            })?;

        Ok(Self {
            width: enc_w,
            height: enc_h,
            scale,
            codec,
            encoder_name,
            mailbox,
            closed,
            child,
        })
    }

    /// Non-blocking submission of one full BGRA frame (`width * height * 4` bytes).
    /// Replaces any unencoded older frame in the single-slot mailbox so the Wayland
    /// compositor never stalls waiting for `ffmpeg`.
    pub fn push_bgra_frame(&mut self, bgra_pixels: Vec<u8>, pts_ms: u64) -> std::io::Result<()> {
        if self.closed.load(Ordering::Relaxed) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "video encoder thread closed",
            ));
        }
        let expected = (self.width as usize) * (self.height as usize) * 4;
        if bgra_pixels.len() != expected {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                format!("expected {expected} BGRA bytes, got {}", bgra_pixels.len()),
            ));
        }
        let (lock, cvar) = &*self.mailbox;
        if let Ok(mut guard) = lock.lock() {
            *guard = Some((bgra_pixels, pts_ms));
            cvar.notify_one();
        }
        Ok(())
    }
}

impl Drop for SurfaceVideoEncoder {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Relaxed);
        let (lock, cvar) = &*self.mailbox;
        if let Ok(mut guard) = lock.lock() {
            *guard = None;
            cvar.notify_all();
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_video_frame(
    outgoing: &mpsc::Sender<DataMessage>,
    pts_reader: &AtomicU64,
    start_time: Instant,
    surface_id: u32,
    width: u32,
    height: u32,
    scale: u32,
    codec: &str,
    encoder: &str,
    keyframe: bool,
    payload: Vec<u8>,
) {
    let pts = pts_reader.load(Ordering::Relaxed);
    let pts_ms = if pts > 0 {
        pts
    } else {
        start_time.elapsed().as_millis() as u64
    };
    let msg = DataMessage::VideoFrame(VideoFrame {
        surface_id,
        width,
        height,
        scale,
        codec: codec.to_string(),
        encoder: encoder.to_string(),
        pts_ms,
        keyframe,
        payload,
    });
    // Use blocking_send on the dedicated reader thread so an ALREADY-ENCODED P-frame is
    // NEVER dropped (dropping even one P-frame corrupts the H.264/HEVC GOP until the next
    // keyframe). Network backpressure naturally throttles upstream at the single-slot raw
    // mailbox before ffmpeg, preserving 100% visual integrity and low latency.
    if let Err(err) = outgoing.blocking_send(msg) {
        debug!(%err, "outgoing video channel closed");
    }
}

/// Parses an ISO/IEC 14496-15 `AVCDecoderConfigurationRecord` into `(nal_len_size, annex_b_sps_pps)`.
fn parse_avcc_config(avcc: &[u8]) -> Option<(usize, Vec<u8>)> {
    if avcc.len() < 7 || avcc[0] != 1 {
        return None;
    }
    let nal_len_size = ((avcc[4] & 0x03) as usize) + 1;
    let num_sps = (avcc[5] & 0x1F) as usize;
    let mut offset = 6usize;
    let mut out = Vec::new();

    for _ in 0..num_sps {
        if offset + 2 > avcc.len() {
            return None;
        }
        let len = u16::from_be_bytes([avcc[offset], avcc[offset + 1]]) as usize;
        offset += 2;
        if offset + len > avcc.len() {
            return None;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&avcc[offset..offset + len]);
        offset += len;
    }

    if offset >= avcc.len() {
        return None;
    }
    let num_pps = avcc[offset] as usize;
    offset += 1;

    for _ in 0..num_pps {
        if offset + 2 > avcc.len() {
            return None;
        }
        let len = u16::from_be_bytes([avcc[offset], avcc[offset + 1]]) as usize;
        offset += 2;
        if offset + len > avcc.len() {
            return None;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&avcc[offset..offset + len]);
        offset += len;
    }

    Some((nal_len_size, out))
}

/// Parses an ISO/IEC 14496-15 `HEVCDecoderConfigurationRecord` (`hvcC`) into
/// `(nal_len_size, annex_b_vps_sps_pps)`.
fn parse_hvcc_config(hvcc: &[u8]) -> Option<(usize, Vec<u8>)> {
    if hvcc.len() < 23 || hvcc[0] != 1 {
        return None;
    }
    let nal_len_size = ((hvcc[21] & 0x03) as usize) + 1;
    let num_arrays = hvcc[22] as usize;
    let mut offset = 23usize;
    let mut out = Vec::new();

    for _ in 0..num_arrays {
        if offset + 3 > hvcc.len() {
            return None;
        }
        let _nal_type = hvcc[offset] & 0x3F;
        let num_nalus = u16::from_be_bytes([hvcc[offset + 1], hvcc[offset + 2]]) as usize;
        offset += 3;
        for _ in 0..num_nalus {
            if offset + 2 > hvcc.len() {
                return None;
            }
            let len = u16::from_be_bytes([hvcc[offset], hvcc[offset + 1]]) as usize;
            offset += 2;
            if offset + len > hvcc.len() {
                return None;
            }
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&hvcc[offset..offset + len]);
            offset += len;
        }
    }

    Some((nal_len_size, out))
}

/// Converts length-prefixed AVCC/HVCC NALU payload bytes into Annex-B (`00 00 00 01`) NALUs.
fn append_avcc_nalus_as_annex_b(data: &[u8], nal_len_size: usize, out: &mut Vec<u8>) -> bool {
    let mut offset = 0usize;
    let mut wrote_any = false;
    while offset + nal_len_size <= data.len() {
        let mut len = 0usize;
        for b in &data[offset..offset + nal_len_size] {
            len = (len << 8) | (*b as usize);
        }
        offset += nal_len_size;
        if len == 0 || offset + len > data.len() {
            return false;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&data[offset..offset + len]);
        offset += len;
        wrote_any = true;
    }
    wrote_any
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn find_h264_nal_types(au: &[u8]) -> Vec<u8> {
        let mut types = Vec::new();
        let mut i = 0;
        while i + 4 < au.len() {
            if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 0 && au[i + 3] == 1 {
                types.push(au[i + 4] & 0x1F);
                i += 4;
            } else {
                i += 1;
            }
        }
        types
    }

    fn find_hevc_nal_types(au: &[u8]) -> Vec<u8> {
        let mut types = Vec::new();
        let mut i = 0;
        while i + 4 < au.len() {
            if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 0 && au[i + 3] == 1 {
                types.push((au[i + 4] >> 1) & 0x3F);
                i += 4;
            } else {
                i += 1;
            }
        }
        types
    }

    fn test_gradient_frame(w: u32, h: u32) -> Vec<u8> {
        let mut frame = vec![0u8; (w as usize) * (h as usize) * 4];
        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) as usize) * 4;
                frame[idx] = (x * 2) as u8;
                frame[idx + 1] = (y * 2) as u8;
                frame[idx + 2] = 180;
                frame[idx + 3] = 255;
            }
        }
        frame
    }

    #[test]
    fn encodes_bgra_frame_to_valid_h264_keyframe() {
        let kind = detect_best_h264_encoder();
        assert_ne!(
            kind,
            H264EncoderKind::Unavailable,
            "expected ffmpeg H.264 encoder on Linux"
        );

        let (tx, mut rx) = mpsc::channel(16);
        let mut encoder =
            SurfaceVideoEncoder::start(1, 160, 120, 1, VideoCodec::H264, Instant::now(), tx)
                .expect("start h264 encoder");

        encoder
            .push_bgra_frame(test_gradient_frame(160, 120), 100)
            .expect("push frame 1");

        let start = Instant::now();
        let mut received = None;
        while start.elapsed() < Duration::from_secs(3) {
            if let Ok(msg) = rx.try_recv() {
                received = Some(msg);
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        let Some(DataMessage::VideoFrame(vf)) = received else {
            panic!("expected encoded H.264 VideoFrame within 3s");
        };
        assert_eq!(vf.codec, "h264");
        assert_eq!(vf.width, 160);
        assert_eq!(vf.height, 120);
        assert!(vf.keyframe, "first H.264 frame must be an IDR keyframe");
        let nal_types = find_h264_nal_types(&vf.payload);
        assert!(nal_types.contains(&7), "missing SPS in {nal_types:?}");
        assert!(nal_types.contains(&8), "missing PPS in {nal_types:?}");
        assert!(nal_types.contains(&5), "missing IDR in {nal_types:?}");
    }

    #[test]
    fn encodes_bgra_frame_to_valid_hevc_keyframe() {
        let kind = detect_best_hevc_encoder();
        assert_ne!(
            kind,
            HevcEncoderKind::Unavailable,
            "expected ffmpeg H.265/HEVC encoder on Linux"
        );

        let (tx, mut rx) = mpsc::channel(16);
        let mut encoder =
            SurfaceVideoEncoder::start(2, 160, 120, 1, VideoCodec::Hevc, Instant::now(), tx)
                .expect("start hevc encoder");

        encoder
            .push_bgra_frame(test_gradient_frame(160, 120), 100)
            .expect("push hevc frame 1");

        let start = Instant::now();
        let mut received = None;
        while start.elapsed() < Duration::from_secs(3) {
            if let Ok(msg) = rx.try_recv() {
                received = Some(msg);
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        let Some(DataMessage::VideoFrame(vf)) = received else {
            panic!("expected encoded HEVC VideoFrame within 3s");
        };
        assert_eq!(vf.codec, "hevc");
        assert_eq!(vf.width, 160);
        assert_eq!(vf.height, 120);
        assert!(vf.keyframe, "first HEVC frame must be a keyframe");
        let nal_types = find_hevc_nal_types(&vf.payload);
        assert!(nal_types.contains(&32), "missing VPS (32) in {nal_types:?}");
        assert!(nal_types.contains(&33), "missing SPS (33) in {nal_types:?}");
        assert!(nal_types.contains(&34), "missing PPS (34) in {nal_types:?}");
        assert!(
            nal_types.iter().any(|&t| (19..=21).contains(&t)),
            "missing IDR/CRA slice in {nal_types:?}"
        );
    }
}
