//! Pure-Rust headless Wayland server per launched app session.
//!
//! Speaks standard Wayland (`wl_compositor`, `wl_shm`, `wl_seat`, `wl_output`,
//! `wl_subcompositor`, `wl_data_device_manager`, `xdg_wm_base`,
//! `zxdg_decoration_manager_v1`) on an isolated socket
//! `$XDG_RUNTIME_DIR/maxgus-wl-<uuid>.sock`, extracts damaged `wl_shm`
//! rectangles safely via `FileExt::read_exact_at`, compresses them with LZ4,
//! bridges bidirectional clipboard (`wl_data_device`), and relays input events.

use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::fs::FileExt;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use maxgus_protocol::data_plane::{
    CursorShape, DataClipboardUpdate, DataMessage, FrameUpdate, PopupOpened, WindowClosed,
    WindowHints, WindowMetadata, WindowOpened,
};
use tokio::sync::mpsc;
use tracing::{debug, info, warn};
use wayland_protocols::wp::cursor_shape::v1::server::{
    wp_cursor_shape_device_v1::{self, WpCursorShapeDeviceV1},
    wp_cursor_shape_manager_v1::{self, WpCursorShapeManagerV1},
};
use wayland_protocols::wp::viewporter::server::{
    wp_viewport::{self, WpViewport},
    wp_viewporter::{self, WpViewporter},
};
use wayland_protocols::xdg::decoration::zv1::server::{
    zxdg_decoration_manager_v1::{self, ZxdgDecorationManagerV1},
    zxdg_toplevel_decoration_v1::{self, ZxdgToplevelDecorationV1},
};
use wayland_protocols::xdg::shell::server::{
    xdg_popup::{self, XdgPopup},
    xdg_positioner::{self, XdgPositioner},
    xdg_surface::{self, XdgSurface},
    xdg_toplevel::{self, XdgToplevel},
    xdg_wm_base::{self, XdgWmBase},
};
use wayland_server::backend::{ClientData, ClientId, DisconnectReason};
use wayland_server::protocol::{
    wl_buffer::{self, WlBuffer},
    wl_callback::{self, WlCallback},
    wl_compositor::{self, WlCompositor},
    wl_data_device::{self, WlDataDevice},
    wl_data_device_manager::{self, WlDataDeviceManager},
    wl_data_offer::{self, WlDataOffer},
    wl_data_source::{self, WlDataSource},
    wl_keyboard::{self, WlKeyboard},
    wl_output::{self, WlOutput},
    wl_pointer::{self, WlPointer},
    wl_region::{self, WlRegion},
    wl_seat::{self, WlSeat},
    wl_shm::{self, WlShm},
    wl_shm_pool::{self, WlShmPool},
    wl_subcompositor::{self, WlSubcompositor},
    wl_subsurface::{self, WlSubsurface},
    wl_surface::{self, WlSurface},
};
use wayland_server::{
    Client, DataInit, Dispatch, Display, DisplayHandle, GlobalDispatch, ListeningSocket, New,
    Resource, WEnum,
};

use crate::clipboard::{
    CLIPBOARD_CHUNK_SIZE, MAX_CLIPBOARD_BYTES, MAX_STREAM_CLIPBOARD_BYTES, MIME_MAXGUS_FILES,
    MIME_MAXGUS_STAGED_URIS, StagedClipboardFiles, parse_file_uris, staged_files_from_paths,
    stream_paths_for_clipboard, unpack_and_stage,
};
use crate::compress_shm_delta;
use crate::keymap::create_keymap_fd;
use crate::video::{
    SurfaceVideoEncoder, VideoCodec, compute_video_dimensions, downsample_bgra_2x,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StreamMode {
    Auto,
    Lz4,
    H264,
    Hevc,
}

struct DummyClientData;
impl ClientData for DummyClientData {
    fn initialized(&self, _client_id: ClientId) {}
    fn disconnected(&self, _client_id: ClientId, _reason: DisconnectReason) {}
}

struct ShmPoolData {
    file: File,
    size: AtomicUsize,
}

#[derive(Clone)]
struct ShmBufferInfo {
    /// Holds the backing shm pool alive even after `wl_shm_pool.destroy` (Wayland spec).
    pool: Arc<ShmPoolData>,
    offset: usize,
    width: u32,
    height: u32,
    stride: u32,
    format: wl_shm::Format,
}

#[derive(Clone, Copy, Debug)]
struct DamageRect {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    in_buffer_coords: bool,
}

#[derive(Clone, Copy, Debug)]
struct PositionerState {
    width: i32,
    height: i32,
    anchor_x: i32,
    anchor_y: i32,
    anchor_w: i32,
    anchor_h: i32,
    anchor: xdg_positioner::Anchor,
    gravity: xdg_positioner::Gravity,
    offset_x: i32,
    offset_y: i32,
}

impl Default for PositionerState {
    fn default() -> Self {
        Self {
            width: 200,
            height: 150,
            anchor_x: 0,
            anchor_y: 0,
            anchor_w: 0,
            anchor_h: 0,
            anchor: xdg_positioner::Anchor::None,
            gravity: xdg_positioner::Gravity::None,
            offset_x: 0,
            offset_y: 0,
        }
    }
}

impl PositionerState {
    fn compute_rect(&self) -> (i32, i32, i32, i32) {
        let w = self.width.max(1);
        let h = self.height.max(1);

        let ax = match self.anchor {
            xdg_positioner::Anchor::Left
            | xdg_positioner::Anchor::TopLeft
            | xdg_positioner::Anchor::BottomLeft => self.anchor_x,
            xdg_positioner::Anchor::Right
            | xdg_positioner::Anchor::TopRight
            | xdg_positioner::Anchor::BottomRight => self.anchor_x + self.anchor_w,
            _ => self.anchor_x + self.anchor_w / 2,
        };
        let ay = match self.anchor {
            xdg_positioner::Anchor::Top
            | xdg_positioner::Anchor::TopLeft
            | xdg_positioner::Anchor::TopRight => self.anchor_y,
            xdg_positioner::Anchor::Bottom
            | xdg_positioner::Anchor::BottomLeft
            | xdg_positioner::Anchor::BottomRight => self.anchor_y + self.anchor_h,
            _ => self.anchor_y + self.anchor_h / 2,
        };

        let x = match self.gravity {
            xdg_positioner::Gravity::Left
            | xdg_positioner::Gravity::TopLeft
            | xdg_positioner::Gravity::BottomLeft => ax - w,
            xdg_positioner::Gravity::Right
            | xdg_positioner::Gravity::TopRight
            | xdg_positioner::Gravity::BottomRight => ax,
            _ => ax - w / 2,
        } + self.offset_x;

        let y = match self.gravity {
            xdg_positioner::Gravity::Top
            | xdg_positioner::Gravity::TopLeft
            | xdg_positioner::Gravity::TopRight => ay - h,
            xdg_positioner::Gravity::Bottom
            | xdg_positioner::Gravity::BottomLeft
            | xdg_positioner::Gravity::BottomRight => ay,
            _ => ay - h / 2,
        } + self.offset_y;

        (x, y, w, h)
    }
}

struct PopupRole {
    parent_surface_id: u32,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    xdg_popup: XdgPopup,
}

#[derive(Clone)]
struct SubsurfaceRole {
    parent_surface_id: u32,
    x: i32,
    y: i32,
    sync: bool,
    z_order: i64,
}

#[derive(Clone)]
struct CommittedSubsurface {
    width: u32,
    height: u32,
    scale: u32,
    viewport_dst: Option<(u32, u32)>,
    pixels: Arc<Vec<u8>>,
}

#[derive(Clone, Default)]
struct RegionState {
    /// Ordered `(is_add, x, y, width, height)` rectangles from `wl_region.add`/`subtract`.
    ops: Vec<(bool, i32, i32, i32, i32)>,
}

impl RegionState {
    fn is_empty(&self) -> bool {
        !self
            .ops
            .iter()
            .any(|&(is_add, _, _, w, h)| is_add && w > 0 && h > 0)
    }

    fn contains(&self, px: f64, py: f64) -> bool {
        let mut inside = false;
        for &(is_add, x, y, w, h) in &self.ops {
            if w <= 0 || h <= 0 {
                continue;
            }
            let x0 = f64::from(x);
            let y0 = f64::from(y);
            if px >= x0 && px < x0 + f64::from(w) && py >= y0 && py < y0 + f64::from(h) {
                inside = is_add;
            }
        }
        inside
    }
}

#[derive(Clone, Default)]
enum InputRegion {
    #[default]
    Infinite,
    Region(RegionState),
}

impl InputRegion {
    fn is_empty(&self) -> bool {
        match self {
            Self::Infinite => false,
            Self::Region(r) => r.is_empty(),
        }
    }

    fn contains(&self, px: f64, py: f64) -> bool {
        match self {
            Self::Infinite => true,
            Self::Region(r) => r.contains(px, py),
        }
    }
}

struct SurfaceState {
    wl_surface: WlSurface,
    pending_buffer: Option<Option<WlBuffer>>,
    current_scale: u32,
    effective_scale: u32,
    pending_damage: Vec<DamageRect>,
    pending_callbacks: Vec<WlCallback>,
    pending_window_geometry: Option<(i32, i32, i32, i32)>,
    window_geometry: Option<(i32, i32, i32, i32)>,
    pending_viewport_dst: Option<Option<(u32, u32)>>,
    viewport_dst: Option<(u32, u32)>,
    pending_input_region: Option<InputRegion>,
    input_region: InputRegion,
    output_entered: bool,
    last_size: Option<(u32, u32)>,
    last_logical_size: Option<(u32, u32)>,
    cached_bgra: Option<(u32, u32, Vec<u8>)>,
    cached_pixel_format: &'static str,
    min_size: (u32, u32),
    max_size: (u32, u32),
    is_toplevel: bool,
    is_cursor: bool,
    popup: Option<PopupRole>,
    subsurface: Option<SubsurfaceRole>,
    subsurface_pixels: Option<CommittedSubsurface>,
    subsurface_dirty: bool,
    mapped: bool,
    initial_configure_sent: bool,
    title: String,
    app_id: String,
    xdg_surface: Option<XdgSurface>,
    xdg_toplevel: Option<XdgToplevel>,
    video_encoder: Option<SurfaceVideoEncoder>,
    recent_large_commits: VecDeque<Instant>,
    last_frame_was_video: bool,
    needs_full_lz4_refresh: bool,
}

impl SurfaceState {
    /// Computes the `(scale_x, scale_y, effective_integer_scale)` mapping surface-local
    /// logical coordinates to buffer pixels, honoring `wp_viewport.set_destination` (used by
    /// Chromium/Edge/Electron and GTK4 for HiDPI while leaving `wl_surface.buffer_scale = 1`).
    fn effective_scales(&self, buf_w: u32, buf_h: u32, buffer_scale: u32) -> (f64, f64, u32) {
        if let Some((vw, vh)) = self.viewport_dst
            && vw > 0
            && vh > 0
        {
            let sx = f64::from(buf_w) / f64::from(vw);
            let sy = f64::from(buf_h) / f64::from(vh);
            let eff = sx.max(sy).round().max(1.0) as u32;
            return (sx, sy, eff);
        }
        let s = buffer_scale.max(1);
        (f64::from(s), f64::from(s), s)
    }

    fn visible_rect(&self, buf_w: u32, buf_h: u32, buffer_scale: u32) -> (u32, u32, u32, u32) {
        let (sx, sy, _) = self.effective_scales(buf_w, buf_h, buffer_scale);
        visible_rect_for_geometry(self.window_geometry, buf_w, buf_h, sx, sy)
    }

    fn pointer_offset(&self) -> (f64, f64) {
        if let Some((gx, gy, gw, gh)) = self.window_geometry
            && gw > 0
            && gh > 0
        {
            return (f64::from(gx.max(0)), f64::from(gy.max(0)));
        }
        (0.0, 0.0)
    }
}

fn visible_rect_for_geometry(
    window_geometry: Option<(i32, i32, i32, i32)>,
    buf_w: u32,
    buf_h: u32,
    scale_x: f64,
    scale_y: f64,
) -> (u32, u32, u32, u32) {
    if let Some((gx, gy, gw, gh)) = window_geometry
        && gw > 0
        && gh > 0
    {
        let cx = ((f64::from(gx.max(0)) * scale_x).round() as u32).min(buf_w);
        let cy = ((f64::from(gy.max(0)) * scale_y).round() as u32).min(buf_h);
        let cw = ((f64::from(gw) * scale_x).round() as u32).min(buf_w.saturating_sub(cx));
        let ch = ((f64::from(gh) * scale_y).round() as u32).min(buf_h.saturating_sub(cy));
        if cw > 0 && ch > 0 {
            return (cx, cy, cw, ch);
        }
    }
    (0, 0, buf_w, buf_h)
}

#[derive(Clone)]
enum ClipboardEntry {
    Raw {
        mime_type: String,
        data: Arc<Vec<u8>>,
    },
    Files {
        uri_list: Arc<Vec<u8>>,
        gnome_copied: Arc<Vec<u8>>,
        plain_paths: Arc<Vec<u8>>,
        inline_image: Option<(String, Arc<Vec<u8>>)>,
    },
}

fn single_file_image_mime(path: &std::path::Path) -> Option<&'static str> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "webp" => Some("image/webp"),
        "gif" => Some("image/gif"),
        _ => None,
    }
}

impl ClipboardEntry {
    fn from_staged(staged: StagedClipboardFiles) -> Self {
        let inline_image = if staged.top_level_paths.len() == 1 {
            let p = &staged.top_level_paths[0];
            single_file_image_mime(p).and_then(|mime| {
                std::fs::read(p)
                    .ok()
                    .map(|bytes| (mime.to_string(), Arc::new(bytes)))
            })
        } else {
            None
        };
        Self::Files {
            uri_list: Arc::new(staged.uri_list),
            gnome_copied: Arc::new(staged.gnome_copied),
            plain_paths: Arc::new(staged.plain_paths),
            inline_image,
        }
    }

    fn from_update(cb: DataClipboardUpdate) -> Option<Self> {
        if cb.mime_type == MIME_MAXGUS_STAGED_URIS {
            let paths = parse_file_uris(&cb.data, false)?;
            Some(Self::from_staged(staged_files_from_paths(paths)))
        } else if cb.mime_type == MIME_MAXGUS_FILES {
            match unpack_and_stage(&cb.data) {
                Ok(staged) => {
                    info!(
                        count = staged.top_level_paths.len(),
                        bytes = cb.data.len(),
                        "staged remote clipboard files on Linux"
                    );
                    Some(Self::from_staged(staged))
                }
                Err(err) => {
                    warn!(%err, "failed to stage remote clipboard file bundle");
                    None
                }
            }
        } else {
            Some(Self::Raw {
                mime_type: cb.mime_type,
                data: Arc::new(cb.data),
            })
        }
    }

    fn payload_for_mime(&self, requested_mime: &str) -> Arc<Vec<u8>> {
        match self {
            Self::Raw { data, .. } => Arc::clone(data),
            Self::Files {
                uri_list,
                gnome_copied,
                plain_paths,
                inline_image,
            } => {
                if let Some((img_mime, img_bytes)) = inline_image
                    && requested_mime == img_mime
                {
                    return Arc::clone(img_bytes);
                }
                if requested_mime == "x-special/gnome-copied-files" {
                    Arc::clone(gnome_copied)
                } else if requested_mime == "text/uri-list" {
                    Arc::clone(uri_list)
                } else {
                    Arc::clone(plain_paths)
                }
            }
        }
    }
}

struct CompositorState {
    dh: DisplayHandle,
    runtime_dir: PathBuf,
    output_scale: i32,
    start_time: Instant,
    next_id: u32,
    next_serial: u32,
    next_z_order: i64,
    pools: HashMap<u32, Arc<ShmPoolData>>,
    buffers: HashMap<u32, ShmBufferInfo>,
    regions: HashMap<u32, RegionState>,
    surfaces: HashMap<u32, SurfaceState>,
    xdg_surface_to_surface_id: HashMap<u32, u32>,
    xdg_toplevel_to_surface_id: HashMap<u32, u32>,
    xdg_popup_to_surface_id: HashMap<u32, u32>,
    positioners: HashMap<u32, PositionerState>,
    outputs: Vec<WlOutput>,
    pointers: Vec<WlPointer>,
    keyboards: Vec<WlKeyboard>,
    data_devices: Vec<WlDataDevice>,
    data_sources: HashMap<u32, Vec<String>>,
    data_offers: HashMap<u32, ClipboardEntry>,
    remote_clipboard: Option<ClipboardEntry>,
    pointer_entered_surface: Option<u32>,
    keyboard_entered_surface: Option<u32>,
    stream_mode: StreamMode,
    mapped_toplevels: Arc<AtomicUsize>,
    outgoing_ctrl: mpsc::Sender<DataMessage>,
    outgoing_frames: mpsc::Sender<DataMessage>,
}

impl CompositorState {
    fn alloc_id(&mut self) -> u32 {
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1).max(1);
        id
    }

    fn next_serial(&mut self) -> u32 {
        let s = self.next_serial;
        self.next_serial = self.next_serial.wrapping_add(1).max(1);
        s
    }

    fn elapsed_ms(&self) -> u32 {
        self.start_time.elapsed().as_millis() as u32
    }

    fn send_event(&self, msg: DataMessage) -> bool {
        let target = match msg {
            DataMessage::FrameUpdate(_) | DataMessage::VideoFrame(_) => &self.outgoing_frames,
            _ => &self.outgoing_ctrl,
        };
        if let Err(err) = target.try_send(msg) {
            debug!(%err, "dropping or backpressured outgoing data plane message");
            return false;
        }
        true
    }

    fn sync_mapped_toplevel_count(&self) {
        let count = self
            .surfaces
            .values()
            .filter(|s| s.mapped && s.is_toplevel && s.wl_surface.is_alive())
            .count();
        self.mapped_toplevels.store(count, Ordering::Relaxed);
    }

    /// Detects disconnected child/secondary Wayland clients whose `wl_surface` resources
    /// are no longer alive, emits `WindowClosed` to macOS, and cleans up stale state.
    fn prune_dead_surfaces(&mut self) {
        let dead_ids: Vec<u32> = self
            .surfaces
            .iter()
            .filter(|(_, s)| !s.wl_surface.is_alive())
            .map(|(&id, _)| id)
            .collect();
        if dead_ids.is_empty() {
            return;
        }
        for sid in dead_ids {
            if let Some(removed) = self.surfaces.remove(&sid)
                && removed.mapped
            {
                self.send_event(DataMessage::WindowClosed(WindowClosed { surface_id: sid }));
            }
            if self.pointer_entered_surface == Some(sid) {
                self.pointer_entered_surface = None;
            }
            if self.keyboard_entered_surface == Some(sid) {
                self.keyboard_entered_surface = None;
            }
            self.xdg_surface_to_surface_id.retain(|_, v| *v != sid);
            self.xdg_toplevel_to_surface_id.retain(|_, v| *v != sid);
            self.xdg_popup_to_surface_id.retain(|_, v| *v != sid);
        }
        self.sync_mapped_toplevel_count();
    }

    /// Decides whether `surface_id` should use H.264 / HEVC video encoding for this commit.
    fn desired_video_codec(
        &mut self,
        surface_id: u32,
        is_toplevel: bool,
        rw: u32,
        rh: u32,
        cw: u32,
        ch: u32,
    ) -> Option<VideoCodec> {
        if !is_toplevel || cw < 16 || ch < 16 || rw == 0 || rh == 0 {
            return None;
        }
        match self.stream_mode {
            StreamMode::H264 => Some(VideoCodec::H264),
            StreamMode::Hevc => Some(VideoCodec::Hevc),
            StreamMode::Lz4 => None,
            StreamMode::Auto => {
                let now = Instant::now();
                let is_large_update =
                    u64::from(rw) * u64::from(rh) * 4 >= u64::from(cw) * u64::from(ch);
                let s = self.surfaces.get_mut(&surface_id)?;
                while let Some(&front) = s.recent_large_commits.front() {
                    if now.duration_since(front) > Duration::from_secs(1) {
                        s.recent_large_commits.pop_front();
                    } else {
                        break;
                    }
                }
                if is_large_update {
                    s.recent_large_commits.push_back(now);
                }
                if s.recent_large_commits.len() >= 8 {
                    Some(VideoCodec::H264)
                } else {
                    None
                }
            }
        }
    }

    /// Pushes a full visible BGRA frame `(cw x ch)` into `surface_id`'s non-blocking
    /// H.264 / HEVC encoder (downscaling > 1920x1200 Retina frames 2x for smooth 30–60 fps).
    #[allow(clippy::too_many_arguments)]
    fn push_surface_video_frame(
        &mut self,
        surface_id: u32,
        codec: VideoCodec,
        cw: u32,
        ch: u32,
        scale: u32,
        full_bgra: Vec<u8>,
        elapsed_ms: u64,
    ) -> bool {
        let (enc_w, enc_h, out_scale, downsample) = compute_video_dimensions(cw, ch, scale);
        let payload_bgra = if downsample {
            downsample_bgra_2x(&full_bgra, cw, ch, enc_w, enc_h)
        } else if enc_w != cw || enc_h != ch {
            // Trim odd 1px edge so encoder receives exact even dimensions.
            let mut trimmed = vec![0u8; (enc_w as usize) * (enc_h as usize) * 4];
            let src_stride = (cw as usize) * 4;
            let dst_stride = (enc_w as usize) * 4;
            for row in 0..(enc_h as usize) {
                let s0 = row * src_stride;
                let d0 = row * dst_stride;
                if s0 + dst_stride <= full_bgra.len() {
                    trimmed[d0..d0 + dst_stride]
                        .copy_from_slice(&full_bgra[s0..s0 + dst_stride]);
                }
            }
            trimmed
        } else {
            full_bgra
        };

        let start_time = self.start_time;
        let outgoing_frames = self.outgoing_frames.clone();
        let Some(s) = self.surfaces.get_mut(&surface_id) else {
            return false;
        };
        let needs_restart = s.video_encoder.as_ref().is_none_or(|enc| {
            enc.width != enc_w
                || enc.height != enc_h
                || enc.scale != out_scale
                || enc.codec != codec
        });
        if needs_restart {
            match SurfaceVideoEncoder::start(
                surface_id,
                enc_w,
                enc_h,
                out_scale,
                codec,
                start_time,
                outgoing_frames,
            ) {
                Ok(enc) => s.video_encoder = Some(enc),
                Err(err) => {
                    warn!(%err, ?codec, "video encoder unavailable; falling back to LZ4");
                    s.video_encoder = None;
                }
            }
        }
        if let Some(enc) = s.video_encoder.as_mut() {
            if enc.push_bgra_frame(payload_bgra, elapsed_ms).is_ok() {
                return true;
            }
            s.video_encoder = None;
        }
        false
    }

    fn push_clipboard_offer_to_devices(&mut self) {
        let Some(entry) = self.remote_clipboard.clone() else {
            return;
        };
        // Wayland wl_data_device spec: only deliver selection offers to a client
        // that currently has keyboard focus on a mapped surface. Sending `selection`
        // earlier (e.g. during `get_data_device` inside Qt6's `QWaylandDisplay::initialize()`)
        // crashes Qt6 apps (`QWaylandDataDevice::data_device_selection`).
        let Some(focused_surface_id) = self.keyboard_entered_surface else {
            return;
        };
        let Some(focused_client_id) = self
            .surfaces
            .get(&focused_surface_id)
            .filter(|s| s.mapped)
            .and_then(|s| s.wl_surface.client())
            .map(|c| c.id())
        else {
            return;
        };

        let dh = self.dh.clone();
        self.data_devices.retain(|dev| dev.is_alive());
        let devices = self.data_devices.clone();

        for dev in devices {
            let Some(client) = dev.client() else {
                continue;
            };
            if client.id() != focused_client_id {
                continue;
            }
            let offer_id = self.alloc_id();
            let Ok(offer) = client.create_resource::<WlDataOffer, u32, CompositorState>(
                &dh,
                dev.version(),
                offer_id,
            ) else {
                continue;
            };
            self.data_offers.insert(offer_id, entry.clone());
            dev.data_offer(&offer);

            match &entry {
                ClipboardEntry::Files { inline_image, .. } => {
                    offer.offer("text/uri-list".to_string());
                    offer.offer("x-special/gnome-copied-files".to_string());
                    if let Some((img_mime, _)) = inline_image {
                        offer.offer(img_mime.clone());
                    }
                    offer.offer("text/plain;charset=utf-8".to_string());
                    offer.offer("text/plain".to_string());
                    offer.offer("UTF8_STRING".to_string());
                }
                ClipboardEntry::Raw { mime_type, .. } if mime_type.starts_with("text/plain") => {
                    offer.offer("text/plain;charset=utf-8".to_string());
                    offer.offer("text/plain".to_string());
                    offer.offer("UTF8_STRING".to_string());
                    offer.offer("STRING".to_string());
                    offer.offer("TEXT".to_string());
                }
                ClipboardEntry::Raw { mime_type, .. } => {
                    offer.offer(mime_type.clone());
                }
            }

            dev.selection(Some(&offer));
        }
    }

    fn send_toplevel_configure(&mut self, surface_id: u32, width: i32, height: i32, focused: bool) {
        let serial = self.next_serial();
        if let Some(surface) = self.surfaces.get_mut(&surface_id) {
            if let Some(toplevel) = &surface.xdg_toplevel {
                if !surface.initial_configure_sent && toplevel.version() >= 4 {
                    // Constrain initial window size so apps never restore/open larger
                    // than a typical macOS screen.
                    toplevel.configure_bounds(1440, 900);
                }
                let mut states = Vec::new();
                if focused {
                    states.extend_from_slice(&(xdg_toplevel::State::Activated as u32).to_ne_bytes());
                }
                toplevel.configure(width, height, states);
            }
            if let Some(xdg_surface) = &surface.xdg_surface {
                xdg_surface.configure(serial);
            }
            surface.initial_configure_sent = true;
        }
    }

    /// Walks up `wl_subsurface` links to find the root toplevel/popup surface and accumulated
    /// logical offset `(x, y)` relative to that root surface.
    fn resolve_subsurface_root(&self, mut surface_id: u32) -> Option<(u32, i32, i32)> {
        let mut total_x = 0i32;
        let mut total_y = 0i32;
        for _ in 0..16 {
            let s = self.surfaces.get(&surface_id)?;
            let Some(sub) = &s.subsurface else {
                if s.is_toplevel || s.popup.is_some() {
                    return Some((surface_id, total_x, total_y));
                }
                return None;
            };
            total_x = total_x.saturating_add(sub.x);
            total_y = total_y.saturating_add(sub.y);
            surface_id = sub.parent_surface_id;
        }
        None
    }

    /// Collects all committed child subsurfaces attached (directly or transitively) to `root_id`,
    /// sorted deterministically in Wayland stacking order (`place_above` / `place_below`).
    fn collect_child_subsurfaces(&self, root_id: u32) -> Vec<(i32, i32, CommittedSubsurface)> {
        let mut entries: Vec<(i64, u32, i32, i32, CommittedSubsurface)> = Vec::new();
        for (&sid, s) in &self.surfaces {
            if let Some(sub) = &s.subsurface
                && let Some(committed) = &s.subsurface_pixels
                && let Some((anc, ox, oy)) = self.resolve_subsurface_root(sid)
                && anc == root_id
            {
                entries.push((sub.z_order, sid, ox, oy, committed.clone()));
            }
        }
        entries.sort_by_key(|&(z, sid, _, _, _)| (z, sid));
        entries
            .into_iter()
            .map(|(_, _, ox, oy, c)| (ox, oy, c))
            .collect()
    }

    /// Hit-tests `(root_x, root_y)` in `root_id`'s logical surface space against all
    /// attached `wl_subsurface`s in top-to-bottom Wayland stacking order, respecting
    /// `wl_surface.set_input_region` so Chromium/Edge `WaylandBubble` subsurfaces
    /// (microphone/camera permission prompts, extensions, dropdowns) receive pointer
    /// focus and clicks while pass-through GPU quad subsurfaces forward input to parent.
    fn hit_test_pointer_surface(&self, root_id: u32, root_x: f64, root_y: f64) -> (u32, f64, f64) {
        let mut candidates: Vec<(i64, u32, i32, i32)> = Vec::new();
        for (&sid, s) in &self.surfaces {
            if let Some(sub) = &s.subsurface
                && !s.input_region.is_empty()
                && let Some((anc, ox, oy)) = self.resolve_subsurface_root(sid)
                && anc == root_id
            {
                candidates.push((sub.z_order, sid, ox, oy));
            }
        }
        // Reverse Z-order: test topmost subsurface first.
        candidates.sort_by_key(|&(z, sid, _, _)| (z, sid));

        for (_, sid, ox, oy) in candidates.into_iter().rev() {
            let Some(s) = self.surfaces.get(&sid) else {
                continue;
            };
            let lx = root_x - f64::from(ox);
            let ly = root_y - f64::from(oy);
            if !s.input_region.contains(lx, ly) {
                continue;
            }

            let within_bounds = if let Some((vw, vh)) = s.viewport_dst
                && vw > 0
                && vh > 0
            {
                lx >= 0.0 && ly >= 0.0 && lx < f64::from(vw) && ly < f64::from(vh)
            } else if let Some(committed) = &s.subsurface_pixels
                && (committed.width > 1 || committed.height > 1)
            {
                let (lw, lh) = if let Some((vw, vh)) = committed.viewport_dst
                    && vw > 0
                    && vh > 0
                {
                    (f64::from(vw), f64::from(vh))
                } else {
                    let sc = f64::from(committed.scale.max(1));
                    (f64::from(committed.width) / sc, f64::from(committed.height) / sc)
                };
                lx >= 0.0 && ly >= 0.0 && lx < lw && ly < lh
            } else if matches!(s.input_region, InputRegion::Region(_)) {
                // Container subsurface (e.g. Chromium WaylandBubble) with an explicit non-empty
                // input_region and a child GPU quad subsurface; `contains(lx, ly)` already matched.
                true
            } else {
                // Container subsurface with default infinite input_region: hit only when the
                // point falls inside one of its committed child subsurfaces.
                self.surfaces.iter().any(|(&child_id, child)| {
                    if let Some(csub) = &child.subsurface
                        && csub.parent_surface_id == sid
                        && let Some(committed) = &child.subsurface_pixels
                        && (committed.width > 1 || committed.height > 1)
                        && let Some((_, cox, coy)) = self.resolve_subsurface_root(child_id)
                    {
                        let clx = root_x - f64::from(cox);
                        let cly = root_y - f64::from(coy);
                        let (cw, ch) = if let Some((vw, vh)) = committed.viewport_dst
                            && vw > 0
                            && vh > 0
                        {
                            (f64::from(vw), f64::from(vh))
                        } else {
                            let sc = f64::from(committed.scale.max(1));
                            (f64::from(committed.width) / sc, f64::from(committed.height) / sc)
                        };
                        clx >= 0.0 && cly >= 0.0 && clx < cw && cly < ch
                    } else {
                        false
                    }
                })
            };

            if within_bounds {
                return (sid, lx, ly);
            }
        }

        (root_id, root_x, root_y)
    }

    fn handle_incoming_input(&mut self, msg: DataMessage) {
        match msg {
            DataMessage::ConfigureWindow(cfg) => {
                self.send_toplevel_configure(
                    cfg.surface_id,
                    cfg.width as i32,
                    cfg.height as i32,
                    true,
                );
            }
            DataMessage::CloseWindow(close) => {
                if let Some(surface) = self.surfaces.get(&close.surface_id)
                    && let Some(toplevel) = &surface.xdg_toplevel
                {
                    toplevel.close();
                }
            }
            DataMessage::WindowFocus(focus) => {
                let serial = self.next_serial();
                self.keyboards.retain(|k| k.is_alive());
                if let Some(surface) = self.surfaces.get(&focus.surface_id) {
                    let wl_surface = surface.wl_surface.clone();
                    let target_client_id = wl_surface.client().map(|c| c.id());
                    let (w, h) = surface
                        .last_logical_size
                        .map(|(lw, lh)| (lw as i32, lh as i32))
                        .or_else(|| {
                            surface.last_size.map(|(bw, bh)| {
                                let scale = surface.effective_scale.max(1);
                                ((bw / scale) as i32, (bh / scale) as i32)
                            })
                        })
                        .unwrap_or((0, 0));
                    if focus.focused {
                        if let Some(prev_sid) = self.keyboard_entered_surface
                            && prev_sid != focus.surface_id
                            && let Some(prev_surface) = self.surfaces.get(&prev_sid)
                        {
                            let prev_wl = prev_surface.wl_surface.clone();
                            let prev_client_id = prev_wl.client().map(|c| c.id());
                            for kbd in &self.keyboards {
                                if kbd.is_alive() && kbd.client().map(|c| c.id()) == prev_client_id {
                                    kbd.leave(serial, &prev_wl);
                                }
                            }
                        }
                        self.keyboard_entered_surface = Some(focus.surface_id);
                        // Wayland spec: deliver selection offer immediately before keyboard enter.
                        self.push_clipboard_offer_to_devices();
                        for kbd in &self.keyboards {
                            if kbd.is_alive() && kbd.client().map(|c| c.id()) == target_client_id {
                                kbd.enter(serial, &wl_surface, Vec::new());
                            }
                        }
                    } else if self.keyboard_entered_surface == Some(focus.surface_id) {
                        for kbd in &self.keyboards {
                            if kbd.is_alive() && kbd.client().map(|c| c.id()) == target_client_id {
                                kbd.leave(serial, &wl_surface);
                            }
                        }
                        self.keyboard_entered_surface = None;
                        // Dismiss any child popups belonging to this parent window on focus loss.
                        for s in self.surfaces.values() {
                            if let Some(p) = &s.popup
                                && p.parent_surface_id == focus.surface_id
                            {
                                p.xdg_popup.popup_done();
                            }
                        }
                    }
                    self.send_toplevel_configure(focus.surface_id, w, h, focus.focused);
                }
            }
            DataMessage::PointerMotion(motion) => {
                let raw_x = f64::from(motion.x_fixed) / 256.0;
                let raw_y = f64::from(motion.y_fixed) / 256.0;
                let serial = self.next_serial();
                self.pointers.retain(|p| p.is_alive());
                if let Some((root_x, root_y)) = self.surfaces.get(&motion.surface_id).map(|s| {
                    let (ox, oy) = s.pointer_offset();
                    let (scaled_x, scaled_y) = if let (Some((cw, ch)), Some((lw, lh))) =
                        (s.last_size, s.last_logical_size)
                        && cw > 0
                        && ch > 0
                        && lw > 0
                        && lh > 0
                    {
                        let eff = f64::from(s.effective_scale.max(1));
                        let client_w = f64::from(cw) / eff;
                        let client_h = f64::from(ch) / eff;
                        (
                            raw_x * (f64::from(lw) / client_w),
                            raw_y * (f64::from(lh) / client_h),
                        )
                    } else {
                        (raw_x, raw_y)
                    };
                    (scaled_x + ox, scaled_y + oy)
                }) {
                    let (hit_sid, x, y) =
                        self.hit_test_pointer_surface(motion.surface_id, root_x, root_y);
                    let Some(wl_surface) = self
                        .surfaces
                        .get(&hit_sid)
                        .map(|s| s.wl_surface.clone())
                    else {
                        return;
                    };
                    let target_client_id = wl_surface.client().map(|c| c.id());
                    let need_enter = self.pointer_entered_surface != Some(hit_sid);
                    if need_enter
                        && let Some(prev_sid) = self.pointer_entered_surface
                        && let Some(prev_surface) = self.surfaces.get(&prev_sid)
                    {
                        let prev_wl = prev_surface.wl_surface.clone();
                        let prev_client_id = prev_wl.client().map(|c| c.id());
                        for ptr in &self.pointers {
                            if ptr.is_alive() && ptr.client().map(|c| c.id()) == prev_client_id {
                                ptr.leave(serial, &prev_wl);
                                if ptr.version() >= 5 {
                                    ptr.frame();
                                }
                            }
                        }
                    }
                    for ptr in &self.pointers {
                        if !ptr.is_alive() || ptr.client().map(|c| c.id()) != target_client_id {
                            continue;
                        }
                        if need_enter {
                            ptr.enter(serial, &wl_surface, x, y);
                        }
                        ptr.motion(motion.time_ms, x, y);
                        if ptr.version() >= 5 {
                            ptr.frame();
                        }
                    }
                    self.pointer_entered_surface = Some(hit_sid);
                }
            }
            DataMessage::PointerLeave(leave) => {
                let serial = self.next_serial();
                self.pointers.retain(|p| p.is_alive());
                if let Some(entered_sid) = self.pointer_entered_surface
                    && (entered_sid == leave.surface_id
                        || self
                            .resolve_subsurface_root(entered_sid)
                            .is_some_and(|(rid, _, _)| rid == leave.surface_id))
                    && let Some(surface) = self.surfaces.get(&entered_sid)
                {
                    let wl_surface = surface.wl_surface.clone();
                    let target_client_id = wl_surface.client().map(|c| c.id());
                    for ptr in &self.pointers {
                        if ptr.is_alive() && ptr.client().map(|c| c.id()) == target_client_id {
                            ptr.leave(serial, &wl_surface);
                            if ptr.version() >= 5 {
                                ptr.frame();
                            }
                        }
                    }
                    self.pointer_entered_surface = None;
                }
            }
            DataMessage::PointerButton(btn) => {
                let serial = self.next_serial();
                let target_client_id = self
                    .surfaces
                    .get(&btn.surface_id)
                    .and_then(|s| s.wl_surface.client())
                    .map(|c| c.id());
                let state = if btn.pressed {
                    wl_pointer::ButtonState::Pressed
                } else {
                    wl_pointer::ButtonState::Released
                };
                for ptr in &self.pointers {
                    if ptr.is_alive()
                        && (target_client_id.is_none()
                            || ptr.client().map(|c| c.id()) == target_client_id)
                    {
                        ptr.button(serial, btn.time_ms, btn.button, state);
                        if ptr.version() >= 5 {
                            ptr.frame();
                        }
                    }
                }
            }
            DataMessage::PointerAxis(axis) => {
                let dx = f64::from(axis.dx_fixed) / 256.0;
                let dy = f64::from(axis.dy_fixed) / 256.0;
                let target_client_id = self
                    .surfaces
                    .get(&axis.surface_id)
                    .and_then(|s| s.wl_surface.client())
                    .map(|c| c.id());
                for ptr in &self.pointers {
                    if !ptr.is_alive()
                        || (target_client_id.is_some()
                            && ptr.client().map(|c| c.id()) != target_client_id)
                    {
                        continue;
                    }
                    if ptr.version() >= 5 {
                        ptr.axis_source(wl_pointer::AxisSource::Continuous);
                    }
                    if dy.abs() > f64::EPSILON {
                        ptr.axis(axis.time_ms, wl_pointer::Axis::VerticalScroll, dy);
                    }
                    if dx.abs() > f64::EPSILON {
                        ptr.axis(axis.time_ms, wl_pointer::Axis::HorizontalScroll, dx);
                    }
                    if ptr.version() >= 5 {
                        ptr.frame();
                    }
                }
            }
            DataMessage::KeyboardKey(key) => {
                let serial = self.next_serial();
                self.keyboards.retain(|k| k.is_alive());
                let target_client_id = self
                    .surfaces
                    .get(&key.surface_id)
                    .and_then(|s| s.wl_surface.client())
                    .map(|c| c.id());
                if self.keyboard_entered_surface != Some(key.surface_id)
                    && let Some(surface) = self.surfaces.get(&key.surface_id)
                {
                    let wl_surface = surface.wl_surface.clone();
                    if let Some(prev_sid) = self.keyboard_entered_surface
                        && let Some(prev_surface) = self.surfaces.get(&prev_sid)
                    {
                        let prev_wl = prev_surface.wl_surface.clone();
                        let prev_client_id = prev_wl.client().map(|c| c.id());
                        for kbd in &self.keyboards {
                            if kbd.is_alive() && kbd.client().map(|c| c.id()) == prev_client_id {
                                kbd.leave(serial, &prev_wl);
                            }
                        }
                    }
                    self.keyboard_entered_surface = Some(key.surface_id);
                    self.push_clipboard_offer_to_devices();
                    for kbd in &self.keyboards {
                        if kbd.is_alive() && kbd.client().map(|c| c.id()) == target_client_id {
                            kbd.enter(serial, &wl_surface, Vec::new());
                        }
                    }
                }
                let state = if key.pressed {
                    wl_keyboard::KeyState::Pressed
                } else {
                    wl_keyboard::KeyState::Released
                };
                for kbd in &self.keyboards {
                    if kbd.is_alive()
                        && (target_client_id.is_none()
                            || kbd.client().map(|c| c.id()) == target_client_id)
                    {
                        kbd.key(serial, key.time_ms, key.keycode, state);
                    }
                }
            }
            DataMessage::KeyboardModifiers(mods) => {
                let serial = self.next_serial();
                let target_client_id = self
                    .surfaces
                    .get(&mods.surface_id)
                    .and_then(|s| s.wl_surface.client())
                    .map(|c| c.id());
                for kbd in &self.keyboards {
                    if kbd.is_alive()
                        && (target_client_id.is_none()
                            || kbd.client().map(|c| c.id()) == target_client_id)
                    {
                        kbd.modifiers(serial, mods.depressed, mods.latched, mods.locked, mods.group);
                    }
                }
            }
            DataMessage::SetStreamMode(req) => {
                let next_mode = match req.mode.as_str() {
                    "h264" => StreamMode::H264,
                    "hevc" | "h265" => StreamMode::Hevc,
                    "lz4" => StreamMode::Lz4,
                    _ => StreamMode::Auto,
                };
                info!(mode = ?next_mode, "updated surface stream mode");
                self.stream_mode = next_mode;
                if next_mode == StreamMode::Lz4 {
                    for s in self.surfaces.values_mut() {
                        s.video_encoder = None;
                    }
                }
            }
            DataMessage::ClipboardUpdate(cb) => {
                debug!(mime = %cb.mime_type, bytes = cb.data.len(), "updating Wayland clipboard from remote");
                if let Some(entry) = ClipboardEntry::from_update(cb) {
                    self.remote_clipboard = Some(entry);
                    self.push_clipboard_offer_to_devices();
                }
            }
            _ => {}
        }
    }

    /// Re-composites `(rx, ry, rw, rh)` of `root_id` from its cached parent BGRA pixels
    /// plus all active child subsurfaces in exact Wayland Z-order (preserving transparent
    /// cutouts like Chromium/Edge's omnibox popup over the address bar) and sends the
    /// resulting frame (via H.264/HEVC video or lossless LZ4).
    fn repaint_root_rect_from_cache(
        &mut self,
        root_id: u32,
        mut rx: u32,
        mut ry: u32,
        mut rw: u32,
        mut rh: u32,
        elapsed: u32,
    ) -> bool {
        let Some((
            root_cw,
            root_ch,
            root_scale,
            root_is_toplevel,
            root_gx,
            root_gy,
            pixel_format,
            was_video,
            needs_full_refresh,
        )) = self.surfaces.get(&root_id).and_then(|root| {
            if !root.mapped {
                return None;
            }
            let (cw, ch) = root.last_size?;
            let (gx, gy) = root.pointer_offset();
            Some((
                cw,
                ch,
                root.effective_scale.max(1),
                root.is_toplevel,
                gx,
                gy,
                root.cached_pixel_format,
                root.last_frame_was_video,
                root.needs_full_lz4_refresh,
            ))
        }) else {
            return false;
        };

        let child_subsurfaces = self.collect_child_subsurfaces(root_id);

        // If transitioning from Video back to LZ4 or recovering from a dropped frame,
        // expand to full window so Metal never displays partial black/stale pixels.
        if (was_video || needs_full_refresh) && root_cw > 0 && root_ch > 0 {
            rx = 0;
            ry = 0;
            rw = root_cw;
            rh = root_ch;
        }

        let Some(mut pixels) = self.surfaces.get(&root_id).and_then(|root| {
            extract_cached_bgra_rect(&root.cached_bgra, root_cw, root_ch, rx, ry, rw, rh)
        }) else {
            return false;
        };

        // Guard against flashing solid black when an empty/transparent root container
        // has no active child subsurfaces left (e.g. mid-frame detach in Chromium).
        if child_subsurfaces.is_empty() && !pixels.iter().any(|&b| b != 0) {
            return false;
        }

        overlay_subsurfaces_onto_rect(
            &mut pixels,
            rx,
            ry,
            rw,
            rh,
            root_cw,
            root_ch,
            root_scale,
            root_gx as i32,
            root_gy as i32,
            &child_subsurfaces,
        );

        let mut sent_video = false;
        if rx == 0
            && ry == 0
            && rw == root_cw
            && rh == root_ch
            && let Some(codec) = self.desired_video_codec(
                root_id,
                root_is_toplevel,
                rw,
                rh,
                root_cw,
                root_ch,
            )
        {
            sent_video = self.push_surface_video_frame(
                root_id,
                codec,
                root_cw,
                root_ch,
                root_scale,
                pixels.clone(),
                u64::from(elapsed),
            );
        }

        if sent_video {
            if let Some(root) = self.surfaces.get_mut(&root_id) {
                root.last_frame_was_video = true;
                root.needs_full_lz4_refresh = false;
            }
            return true;
        }

        let compressed = compress_shm_delta(&pixels);
        let queued = self.send_event(DataMessage::FrameUpdate(FrameUpdate {
            surface_id: root_id,
            width: root_cw,
            height: root_ch,
            stride: rw * 4,
            scale: root_scale,
            pixel_format: pixel_format.to_string(),
            rect_x: rx,
            rect_y: ry,
            rect_w: rw,
            rect_h: rh,
            compression: "lz4".to_string(),
            payload: compressed,
        }));
        if let Some(root) = self.surfaces.get_mut(&root_id) {
            if queued && rx == 0 && ry == 0 && rw == root_cw && rh == root_ch {
                root.last_frame_was_video = false;
                root.needs_full_lz4_refresh = false;
            } else if !queued {
                root.needs_full_lz4_refresh = true;
            }
        }
        true
    }

    fn process_surface_commit(&mut self, surface_id: u32) {
        let elapsed = self.elapsed_ms();

        let needs_initial_configure = self
            .surfaces
            .get(&surface_id)
            .is_some_and(|s| s.is_toplevel && !s.initial_configure_sent);
        if needs_initial_configure {
            self.send_toplevel_configure(surface_id, 0, 0, true);
        }

        let Some(surface) = self.surfaces.get_mut(&surface_id) else {
            return;
        };

        if let Some(geom) = surface.pending_window_geometry.take() {
            surface.window_geometry = if geom.2 > 0 && geom.3 > 0 {
                Some(geom)
            } else {
                None
            };
        }
        if let Some(vp) = surface.pending_viewport_dst.take() {
            surface.viewport_dst = vp;
        }
        if let Some(ir) = surface.pending_input_region.take() {
            surface.input_region = ir;
        }

        let viewport_dst = surface.viewport_dst;

        let needs_output_enter = !surface.output_entered;
        if needs_output_enter {
            surface.output_entered = true;
        }
        let wl_surface_for_enter = surface.wl_surface.clone();
        let callbacks = std::mem::take(&mut surface.pending_callbacks);
        let damage = std::mem::take(&mut surface.pending_damage);
        let buffer_attach = surface.pending_buffer.take();
        let scale = surface.current_scale.max(1);
        let is_toplevel = surface.is_toplevel;
        let is_cursor = surface.is_cursor;
        let is_subsurface = surface.subsurface.is_some();
        let subsurface_is_sync = surface.subsurface.as_ref().is_some_and(|sub| sub.sync);
        let was_subsurface_dirty = surface.subsurface_dirty;
        surface.subsurface_dirty = false;
        let popup_geom = surface
            .popup
            .as_ref()
            .map(|p| (p.parent_surface_id, p.x, p.y, p.width, p.height));
        let was_mapped = surface.mapped;
        let last_size = surface.last_size;
        let title = surface.title.clone();
        let app_id = surface.app_id.clone();

        if needs_output_enter && let Some(surface_client) = wl_surface_for_enter.client() {
            self.outputs.retain(|o| o.is_alive());
            for output in &self.outputs {
                if output.client().is_some_and(|c| c.id() == surface_client.id()) {
                    wl_surface_for_enter.enter(output);
                }
            }
        }

        if buffer_attach.is_none() {
            // Parent committed without attaching a new buffer (e.g., Chromium/Edge committing
            // synchronized child subsurfaces atomically): composite and emit one clean frame!
            if !is_subsurface && !is_cursor && was_subsurface_dirty
                && let Some((cw, ch)) = last_size
            {
                let _ = self.repaint_root_rect_from_cache(surface_id, 0, 0, cw, ch, elapsed);
            }
        } else if let Some(None) = buffer_attach {
            // Client explicitly detached its buffer (`wl_surface.attach(NULL)`).
            if is_subsurface {
                let root_info = self.resolve_subsurface_root(surface_id).and_then(|(rid, _, _)| {
                    self.surfaces
                        .get(&rid)
                        .and_then(|r| r.last_size.map(|(cw, ch)| (rid, cw, ch)))
                });
                if let Some(s) = self.surfaces.get_mut(&surface_id) {
                    s.subsurface_pixels = None;
                }
                if let Some((root_id, cw, ch)) = root_info {
                    if subsurface_is_sync {
                        // Wayland sync subsurface: wait for the parent's atomic commit so
                        // mid-frame buffer swaps never flash black!
                        if let Some(root) = self.surfaces.get_mut(&root_id) {
                            root.subsurface_dirty = true;
                        }
                    } else {
                        let _ = self.repaint_root_rect_from_cache(root_id, 0, 0, cw, ch, elapsed);
                    }
                }
            }
        } else if let Some(Some(wl_buffer)) = buffer_attach {
            let buf_key = *wl_buffer.data::<u32>().unwrap_or(&0);
            if is_cursor {
                // Cursor surfaces are never presented as macOS windows.
            } else if is_subsurface {
                if let Some(buf) = self.buffers.get(&buf_key).cloned()
                    && let Some(pixels) = extract_rect_pixels(&buf.pool, &buf, 0, 0, buf.width, buf.height)
                {
                    let committed = CommittedSubsurface {
                        width: buf.width,
                        height: buf.height,
                        scale,
                        viewport_dst,
                        pixels: Arc::new(pixels),
                    };
                    let prev_sub_dims = self
                        .surfaces
                        .get(&surface_id)
                        .and_then(|s| s.subsurface_pixels.as_ref())
                        .map(|p| (p.width, p.height, p.scale, p.viewport_dst));
                    if prev_sub_dims
                        != Some((
                            committed.width,
                            committed.height,
                            committed.scale,
                            committed.viewport_dst,
                        ))
                    {
                        debug!(
                            surface_id,
                            sub_w = committed.width,
                            sub_h = committed.height,
                            sub_scale = committed.scale,
                            viewport_dst = ?committed.viewport_dst,
                            sync = subsurface_is_sync,
                            "subsurface committed dimensions"
                        );
                    }
                    if let Some(s) = self.surfaces.get_mut(&surface_id) {
                        s.subsurface_pixels = Some(committed.clone());
                    }

                    // Per Wayland wl_subsurface spec, synchronized subsurfaces apply atomically
                    // when their parent surface commits (preventing intermediate black/torn
                    // frames in Chromium/Edge's WaylandFrameManager). Desynchronized subsurfaces
                    // (e.g. Firefox MozContainer) stream immediately.
                    if let Some((root_id, sub_x, sub_y)) = self.resolve_subsurface_root(surface_id) {
                        if subsurface_is_sync {
                            if let Some(root) = self.surfaces.get_mut(&root_id) {
                                root.subsurface_dirty = true;
                            }
                        } else if let Some((
                            root_cw,
                            root_ch,
                            root_scale,
                            root_is_toplevel,
                            root_gx,
                            root_gy,
                        )) = self.surfaces.get(&root_id).and_then(|root| {
                            if !root.mapped {
                                return None;
                            }
                            let (cw, ch) = root.last_size?;
                            let (gx, gy) = root.pointer_offset();
                            Some((cw, ch, root.effective_scale.max(1), root.is_toplevel, gx, gy))
                        }) {
                            let dst_x = sub_x
                                .saturating_mul(root_scale as i32)
                                .saturating_sub((root_gx as i32).saturating_mul(root_scale as i32));
                            let dst_y = sub_y
                                .saturating_mul(root_scale as i32)
                                .saturating_sub((root_gy as i32).saturating_mul(root_scale as i32));

                            if let Some((rx, ry, rw, rh, clipped)) = crop_subsurface_for_root(
                                &committed,
                                dst_x,
                                dst_y,
                                root_cw,
                                root_ch,
                                root_scale,
                            ) {
                                let has_transparency = buf.format == wl_shm::Format::Argb8888
                                    && clipped.iter().skip(3).step_by(4).any(|&a| a < 255);
                                if has_transparency
                                    && self.repaint_root_rect_from_cache(
                                        root_id, rx, ry, rw, rh, elapsed,
                                    )
                                {
                                    // Composited over parent pixels with full alpha preservation.
                                } else {
                                    let mut sent_video = false;
                                    if rx == 0
                                        && ry == 0
                                        && rw == root_cw
                                        && rh == root_ch
                                        && let Some(codec) = self.desired_video_codec(
                                            root_id,
                                            root_is_toplevel,
                                            rw,
                                            rh,
                                            root_cw,
                                            root_ch,
                                        )
                                    {
                                        sent_video = self.push_surface_video_frame(
                                            root_id,
                                            codec,
                                            root_cw,
                                            root_ch,
                                            root_scale,
                                            clipped.clone(),
                                            u64::from(elapsed),
                                        );
                                    }
                                    if sent_video {
                                        if let Some(root) = self.surfaces.get_mut(&root_id) {
                                            root.last_frame_was_video = true;
                                            root.needs_full_lz4_refresh = false;
                                        }
                                    } else {
                                        let compressed = compress_shm_delta(&clipped);
                                        let queued =
                                            self.send_event(DataMessage::FrameUpdate(FrameUpdate {
                                                surface_id: root_id,
                                                width: root_cw,
                                                height: root_ch,
                                                stride: rw * 4,
                                                scale: root_scale,
                                                pixel_format: "bgra8".to_string(),
                                                rect_x: rx,
                                                rect_y: ry,
                                                rect_w: rw,
                                                rect_h: rh,
                                                compression: "lz4".to_string(),
                                                payload: compressed,
                                            }));
                                        if let Some(root) = self.surfaces.get_mut(&root_id) {
                                            if queued
                                                && rx == 0
                                                && ry == 0
                                                && rw == root_cw
                                                && rh == root_ch
                                            {
                                                root.last_frame_was_video = false;
                                                root.needs_full_lz4_refresh = false;
                                            } else if !queued {
                                                root.needs_full_lz4_refresh = true;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else if !is_toplevel && popup_geom.is_none() {
                // Ignore commits on roleless/unassigned surfaces so they never open phantom windows.
            } else if let Some(buf) = self.buffers.get(&buf_key).cloned() {
                let (scale_x, scale_y, eff_scale) = self
                    .surfaces
                    .get(&surface_id)
                    .map(|s| s.effective_scales(buf.width, buf.height, scale))
                    .unwrap_or((f64::from(scale), f64::from(scale), scale));
                let (cx, cy, cw, ch) = self
                    .surfaces
                    .get(&surface_id)
                    .map(|s| s.visible_rect(buf.width, buf.height, scale))
                    .unwrap_or((0, 0, buf.width, buf.height));
                let logical_w = (f64::from(cw) / scale_x).round().max(1.0) as u32;
                let logical_h = (f64::from(ch) / scale_y).round().max(1.0) as u32;
                if let Some(s) = self.surfaces.get_mut(&surface_id) {
                    s.effective_scale = eff_scale;
                }
                let child_subsurfaces = self.collect_child_subsurfaces(surface_id);
                let (root_gx, root_gy) = self
                    .surfaces
                    .get(&surface_id)
                    .map(|s| s.pointer_offset())
                    .unwrap_or((0.0, 0.0));

                if is_toplevel && !was_mapped {
                    if let Some(s) = self.surfaces.get_mut(&surface_id) {
                        s.mapped = true;
                    }
                    self.sync_mapped_toplevel_count();
                    self.send_event(DataMessage::WindowOpened(WindowOpened {
                        surface_id,
                        title: if title.is_empty() { app_id.clone() } else { title },
                        app_id,
                        width: logical_w,
                        height: logical_h,
                    }));
                } else if let Some((parent_surface_id, px, py, pw, ph)) = popup_geom
                    && !was_mapped
                {
                    if let Some(s) = self.surfaces.get_mut(&surface_id) {
                        s.mapped = true;
                    }
                    self.send_event(DataMessage::PopupOpened(PopupOpened {
                        surface_id,
                        parent_surface_id,
                        x: px,
                        y: py,
                        width: logical_w.max(pw).max(1),
                        height: logical_h.max(ph).max(1),
                    }));
                }

                let size_changed = last_size != Some((cw, ch));
                if size_changed {
                    let geom = self.surfaces.get(&surface_id).and_then(|s| s.window_geometry);
                    debug!(
                        surface_id,
                        buf_w = buf.width,
                        buf_h = buf.height,
                        scale,
                        eff_scale,
                        ?viewport_dst,
                        ?geom,
                        crop_x = cx,
                        crop_y = cy,
                        crop_w = cw,
                        crop_h = ch,
                        logical_w,
                        logical_h,
                        "surface committed visible geometry"
                    );
                }
                if let Some(s) = self.surfaces.get_mut(&surface_id) {
                    s.last_size = Some((cw, ch));
                    s.last_logical_size = Some((logical_w, logical_h));
                }

                let (was_video, needs_full_refresh) = self
                    .surfaces
                    .get(&surface_id)
                    .map(|s| (s.last_frame_was_video, s.needs_full_lz4_refresh))
                    .unwrap_or((false, false));

                let resolved_damage: Vec<DamageRect> = damage
                    .into_iter()
                    .map(|d| {
                        if d.in_buffer_coords {
                            d
                        } else {
                            DamageRect {
                                x: (f64::from(d.x) * scale_x).floor() as i32,
                                y: (f64::from(d.y) * scale_y).floor() as i32,
                                w: (f64::from(d.w) * scale_x).ceil() as i32,
                                h: (f64::from(d.h) * scale_y).ceil() as i32,
                                in_buffer_coords: true,
                            }
                        }
                    })
                    .collect();

                let visible_damage =
                    if !was_mapped || size_changed || was_subsurface_dirty || resolved_damage.is_empty()
                    {
                        Some((0, 0, cw, ch))
                    } else {
                        union_damage_rect_in_crop(&resolved_damage, cx, cy, cw, ch)
                    };

                // Decide between H.264/HEVC video pipeline (for toplevels in H264/HEVC mode or
                // high-motion Auto mode) and lossless LZ4 wl_shm deltas.
                let (mut rx, mut ry, mut rw, mut rh) = visible_damage.unwrap_or((0, 0, 0, 0));
                let video_codec =
                    self.desired_video_codec(surface_id, is_toplevel, rw, rh, cw, ch);

                let mut sent_video = false;
                let pixel_format = match buf.format {
                    wl_shm::Format::Argb8888 => "bgra8",
                    _ => "bgrx8",
                };
                if let Some(codec) = video_codec
                    && let Some(mut full_bgra) =
                        extract_rect_pixels(&buf.pool, &buf, cx, cy, cw, ch)
                {
                    if let Some(s) = self.surfaces.get_mut(&surface_id) {
                        update_cached_bgra(&mut s.cached_bgra, cw, ch, 0, 0, cw, ch, &full_bgra);
                        s.cached_pixel_format = pixel_format;
                    }
                    overlay_subsurfaces_onto_rect(
                        &mut full_bgra,
                        0,
                        0,
                        cw,
                        ch,
                        cw,
                        ch,
                        eff_scale,
                        root_gx as i32,
                        root_gy as i32,
                        &child_subsurfaces,
                    );
                    sent_video = self.push_surface_video_frame(
                        surface_id,
                        codec,
                        cw,
                        ch,
                        eff_scale,
                        full_bgra,
                        u64::from(elapsed),
                    );
                }

                if sent_video {
                    if let Some(s) = self.surfaces.get_mut(&surface_id) {
                        s.last_frame_was_video = true;
                        s.needs_full_lz4_refresh = false;
                    }
                } else {
                    // When transitioning from Video back to LZ4 (or recovering from a dropped
                    // frame under backpressure), always send a full-window LZ4 snapshot so the
                    // macOS Metal texture never displays black or stale pixels outside the rect.
                    if (was_video || needs_full_refresh) && cw > 0 && ch > 0 {
                        rx = 0;
                        ry = 0;
                        rw = cw;
                        rh = ch;
                    }
                    if rw > 0
                        && rh > 0
                        && let Some(mut pixels) =
                            extract_rect_pixels(&buf.pool, &buf, cx + rx, cy + ry, rw, rh)
                    {
                        if let Some(s) = self.surfaces.get_mut(&surface_id) {
                            update_cached_bgra(&mut s.cached_bgra, cw, ch, rx, ry, rw, rh, &pixels);
                            s.cached_pixel_format = pixel_format;
                        }
                        overlay_subsurfaces_onto_rect(
                            &mut pixels,
                            rx,
                            ry,
                            rw,
                            rh,
                            cw,
                            ch,
                            eff_scale,
                            root_gx as i32,
                            root_gy as i32,
                            &child_subsurfaces,
                        );
                        let compressed = compress_shm_delta(&pixels);
                        let queued = self.send_event(DataMessage::FrameUpdate(FrameUpdate {
                            surface_id,
                            width: cw,
                            height: ch,
                            stride: rw * 4,
                            scale: eff_scale,
                            pixel_format: pixel_format.to_string(),
                            rect_x: rx,
                            rect_y: ry,
                            rect_w: rw,
                            rect_h: rh,
                            compression: "lz4".to_string(),
                            payload: compressed,
                        }));
                        if let Some(s) = self.surfaces.get_mut(&surface_id) {
                            if queued && rx == 0 && ry == 0 && rw == cw && rh == ch {
                                s.last_frame_was_video = false;
                                s.needs_full_lz4_refresh = false;
                            } else if !queued {
                                s.needs_full_lz4_refresh = true;
                            }
                        }
                    }
                }
            }
            wl_buffer.release();
        }

        for cb in callbacks {
            cb.done(elapsed);
        }
    }
}

fn pick_preferred_mime(offered: &[String]) -> Option<(String, String)> {
    let priorities = [
        ("text/uri-list", "text/uri-list"),
        ("x-special/gnome-copied-files", "x-special/gnome-copied-files"),
        ("text/plain;charset=utf-8", "text/plain;charset=utf-8"),
        ("text/plain", "text/plain;charset=utf-8"),
        ("UTF8_STRING", "text/plain;charset=utf-8"),
        ("STRING", "text/plain;charset=utf-8"),
        ("image/png", "image/png"),
    ];
    for (candidate, normalized) in priorities {
        if offered.iter().any(|m| m == candidate) {
            return Some((candidate.to_string(), normalized.to_string()));
        }
    }
    None
}

fn union_damage_rect_in_crop(
    rects: &[DamageRect],
    crop_x: u32,
    crop_y: u32,
    crop_w: u32,
    crop_h: u32,
) -> Option<(u32, u32, u32, u32)> {
    let cx0 = i64::from(crop_x);
    let cy0 = i64::from(crop_y);
    let cx1 = cx0 + i64::from(crop_w);
    let cy1 = cy0 + i64::from(crop_h);

    let mut min_x = i64::MAX;
    let mut min_y = i64::MAX;
    let mut max_x = i64::MIN;
    let mut max_y = i64::MIN;

    for r in rects {
        if r.w <= 0 || r.h <= 0 {
            continue;
        }
        let x0 = i64::from(r.x).clamp(cx0, cx1);
        let y0 = i64::from(r.y).clamp(cy0, cy1);
        let x1 = (i64::from(r.x) + i64::from(r.w)).clamp(cx0, cx1);
        let y1 = (i64::from(r.y) + i64::from(r.h)).clamp(cy0, cy1);
        if x1 <= x0 || y1 <= y0 {
            continue;
        }
        min_x = min_x.min(x0);
        min_y = min_y.min(y0);
        max_x = max_x.max(x1);
        max_y = max_y.max(y1);
    }

    if min_x >= max_x || min_y >= max_y {
        return None;
    }
    Some((
        (min_x - cx0) as u32,
        (min_y - cy0) as u32,
        (max_x - min_x) as u32,
        (max_y - min_y) as u32,
    ))
}

#[allow(clippy::too_many_arguments)]
fn update_cached_bgra(
    cache: &mut Option<(u32, u32, Vec<u8>)>,
    full_w: u32,
    full_h: u32,
    rx: u32,
    ry: u32,
    rw: u32,
    rh: u32,
    patch: &[u8],
) {
    let expected_patch = (rw as usize).saturating_mul(rh as usize).saturating_mul(4);
    if patch.len() < expected_patch || full_w == 0 || full_h == 0 || rw == 0 || rh == 0 {
        return;
    }
    if rx == 0 && ry == 0 && rw == full_w && rh == full_h {
        *cache = Some((full_w, full_h, patch[..expected_patch].to_vec()));
        return;
    }
    if let Some((cw, ch, buf)) = cache.as_mut()
        && *cw == full_w
        && *ch == full_h
        && rx + rw <= full_w
        && ry + rh <= full_h
    {
        let dst_stride = (full_w as usize) * 4;
        let src_stride = (rw as usize) * 4;
        for row in 0..(rh as usize) {
            let src_start = row * src_stride;
            let dst_start = ((ry as usize) + row) * dst_stride + (rx as usize) * 4;
            if dst_start + src_stride <= buf.len() && src_start + src_stride <= patch.len() {
                buf[dst_start..dst_start + src_stride]
                    .copy_from_slice(&patch[src_start..src_start + src_stride]);
            }
        }
    }
}

fn extract_cached_bgra_rect(
    cache: &Option<(u32, u32, Vec<u8>)>,
    full_w: u32,
    full_h: u32,
    rx: u32,
    ry: u32,
    rw: u32,
    rh: u32,
) -> Option<Vec<u8>> {
    let (cw, ch, buf) = cache.as_ref()?;
    if *cw != full_w || *ch != full_h || rw == 0 || rh == 0 || rx + rw > full_w || ry + rh > full_h
    {
        return None;
    }
    if rx == 0 && ry == 0 && rw == full_w && rh == full_h {
        return Some(buf.clone());
    }
    let src_stride = (full_w as usize) * 4;
    let dst_stride = (rw as usize) * 4;
    let mut out = vec![0u8; dst_stride * (rh as usize)];
    for row in 0..(rh as usize) {
        let src_start = ((ry as usize) + row) * src_stride + (rx as usize) * 4;
        let dst_start = row * dst_stride;
        if src_start + dst_stride > buf.len() {
            return None;
        }
        out[dst_start..dst_start + dst_stride]
            .copy_from_slice(&buf[src_start..src_start + dst_stride]);
    }
    Some(out)
}

fn subsurface_target_size_in_root_pixels(
    sub: &CommittedSubsurface,
    root_w: u32,
    root_h: u32,
    root_scale: u32,
) -> (i64, i64) {
    if let Some((vp_w, vp_h)) = sub.viewport_dst {
        return (
            i64::from(vp_w) * i64::from(root_scale),
            i64::from(vp_h) * i64::from(root_scale),
        );
    }
    let sub_scale = sub.scale.max(1);
    // Firefox's MozContainer subsurface often renders at the parent's HiDPI pixel
    // resolution while leaving buffer_scale=1 (relying on wp_viewporter or matching
    // the parent's physical pixel dimensions). Avoid double-scaling 2x buffers.
    if sub_scale == 1 && root_scale > 1 {
        let root_logical_w = (root_w / root_scale).max(1);
        let root_logical_h = (root_h / root_scale).max(1);
        if sub.width > root_logical_w || sub.height > root_logical_h {
            return (i64::from(sub.width), i64::from(sub.height));
        }
    }
    let scaled_w = ((u64::from(sub.width) * u64::from(root_scale)) / u64::from(sub_scale)) as i64;
    let scaled_h = ((u64::from(sub.height) * u64::from(root_scale)) / u64::from(sub_scale)) as i64;
    (scaled_w, scaled_h)
}

fn crop_subsurface_for_root(
    sub: &CommittedSubsurface,
    dst_x: i32,
    dst_y: i32,
    root_w: u32,
    root_h: u32,
    root_scale: u32,
) -> Option<(u32, u32, u32, u32, Vec<u8>)> {
    let (scaled_w, scaled_h) = subsurface_target_size_in_root_pixels(sub, root_w, root_h, root_scale);
    if scaled_w <= 0 || scaled_h <= 0 {
        return None;
    }

    let x0 = i64::from(dst_x).max(0);
    let y0 = i64::from(dst_y).max(0);
    let x1 = (i64::from(dst_x) + scaled_w).min(i64::from(root_w));
    let y1 = (i64::from(dst_y) + scaled_h).min(i64::from(root_h));
    if x1 <= x0 || y1 <= y0 {
        return None;
    }

    let rw = (x1 - x0) as u32;
    let rh = (y1 - y0) as u32;
    let is_one_to_one = scaled_w == i64::from(sub.width) && scaled_h == i64::from(sub.height);
    let mut out = vec![0u8; (rw as usize) * (rh as usize) * 4];
    for row in 0..(rh as usize) {
        let dy = y0 + row as i64 - i64::from(dst_y);
        if is_one_to_one {
            let sy = dy.clamp(0, i64::from(sub.height.saturating_sub(1))) as usize;
            let sx = (x0 - i64::from(dst_x)).max(0) as usize;
            let src_start = (sy * sub.width as usize + sx) * 4;
            let dst_start = row * (rw as usize) * 4;
            let len = (rw as usize) * 4;
            if src_start + len <= sub.pixels.len() {
                out[dst_start..dst_start + len].copy_from_slice(&sub.pixels[src_start..src_start + len]);
            }
        } else {
            let sy = ((dy * i64::from(sub.height)) / scaled_h)
                .clamp(0, i64::from(sub.height.saturating_sub(1))) as usize;
            for col in 0..(rw as usize) {
                let dx = x0 + col as i64 - i64::from(dst_x);
                let sx = ((dx * i64::from(sub.width)) / scaled_w)
                    .clamp(0, i64::from(sub.width.saturating_sub(1))) as usize;
                let src_idx = (sy * sub.width as usize + sx) * 4;
                let dst_idx = (row * (rw as usize) + col) * 4;
                if src_idx + 4 <= sub.pixels.len() {
                    out[dst_idx..dst_idx + 4].copy_from_slice(&sub.pixels[src_idx..src_idx + 4]);
                }
            }
        }
    }

    Some((x0 as u32, y0 as u32, rw, rh, out))
}

#[allow(clippy::too_many_arguments)]
fn overlay_subsurfaces_onto_rect(
    dst: &mut [u8],
    rect_x: u32,
    rect_y: u32,
    rect_w: u32,
    rect_h: u32,
    root_w: u32,
    root_h: u32,
    root_scale: u32,
    root_gx: i32,
    root_gy: i32,
    subsurfaces: &[(i32, i32, CommittedSubsurface)],
) {
    if subsurfaces.is_empty() {
        return;
    }
    let rx0 = i64::from(rect_x);
    let ry0 = i64::from(rect_y);
    let rx1 = rx0 + i64::from(rect_w);
    let ry1 = ry0 + i64::from(rect_h);

    for (sub_x, sub_y, sub) in subsurfaces {
        let (scaled_w, scaled_h) = subsurface_target_size_in_root_pixels(sub, root_w, root_h, root_scale);
        if scaled_w <= 0 || scaled_h <= 0 {
            continue;
        }
        let dst_x = i64::from(sub_x.saturating_sub(root_gx)) * i64::from(root_scale);
        let dst_y = i64::from(sub_y.saturating_sub(root_gy)) * i64::from(root_scale);

        let x0 = dst_x.max(rx0);
        let y0 = dst_y.max(ry0);
        let x1 = (dst_x + scaled_w).min(rx1);
        let y1 = (dst_y + scaled_h).min(ry1);
        if x1 <= x0 || y1 <= y0 {
            continue;
        }

        for py in y0..y1 {
            let sy = (((py - dst_y) * i64::from(sub.height)) / scaled_h)
                .clamp(0, i64::from(sub.height.saturating_sub(1))) as usize;
            let dst_row = (py - ry0) as usize;
            for px in x0..x1 {
                let sx = (((px - dst_x) * i64::from(sub.width)) / scaled_w)
                    .clamp(0, i64::from(sub.width.saturating_sub(1))) as usize;
                let src_idx = (sy * sub.width as usize + sx) * 4;
                let dst_idx = (dst_row * rect_w as usize + (px - rx0) as usize) * 4;
                if src_idx + 4 > sub.pixels.len() || dst_idx + 4 > dst.len() {
                    continue;
                }
                let a = sub.pixels[src_idx + 3];
                if a == 255 {
                    dst[dst_idx..dst_idx + 4].copy_from_slice(&sub.pixels[src_idx..src_idx + 4]);
                } else if a > 0 {
                    let inv = 255u16 - u16::from(a);
                    for c in 0..3 {
                        let s_val = u16::from(sub.pixels[src_idx + c]);
                        let d_val = u16::from(dst[dst_idx + c]);
                        dst[dst_idx + c] = ((s_val + (d_val * inv) / 255).min(255)) as u8;
                    }
                    dst[dst_idx + 3] = a.saturating_add(((u16::from(dst[dst_idx + 3]) * inv) / 255) as u8);
                }
            }
        }
    }
}

fn extract_rect_pixels(
    pool: &ShmPoolData,
    buf: &ShmBufferInfo,
    rx: u32,
    ry: u32,
    rw: u32,
    rh: u32,
) -> Option<Vec<u8>> {
    let row_bytes = (rw as usize).checked_mul(4)?;
    let total_bytes = row_bytes.checked_mul(rh as usize)?;
    let mut out = vec![0u8; total_bytes];

    for row in 0..(rh as usize) {
        let src_y = (ry as usize).checked_add(row)?;
        let src_row_start = buf
            .offset
            .checked_add(src_y.checked_mul(buf.stride as usize)?)?
            .checked_add((rx as usize).checked_mul(4)?)?;
        let src_row_end = src_row_start.checked_add(row_bytes)?;
        if src_row_end > pool.size.load(Ordering::Relaxed) {
            return None;
        }
        let dst_start = row * row_bytes;
        pool.file
            .read_exact_at(&mut out[dst_start..dst_start + row_bytes], src_row_start as u64)
            .ok()?;
    }
    Some(out)
}

/// Starts a dedicated headless Wayland server on `$XDG_RUNTIME_DIR/<display_name>`
/// on a background OS thread and returns the socket path.
#[allow(clippy::too_many_arguments)]
pub fn spawn_wayland_compositor(
    runtime_dir: PathBuf,
    display_name: String,
    scale_factor_fixed120: u32,
    initial_clipboard: Option<DataClipboardUpdate>,
    mapped_toplevels: Arc<AtomicUsize>,
    outgoing_ctrl: mpsc::Sender<DataMessage>,
    outgoing_frames: mpsc::Sender<DataMessage>,
    mut incoming: mpsc::Receiver<DataMessage>,
) -> std::io::Result<PathBuf> {
    let socket_path = runtime_dir.join(&display_name);
    if socket_path.exists() {
        let _ = std::fs::remove_file(&socket_path);
    }

    let listener = ListeningSocket::bind(&socket_path)
        .map_err(|e| std::io::Error::other(e.to_string()))?;
    let output_scale = ((f64::from(scale_factor_fixed120) / 120.0).round() as i32).clamp(1, 3);
    let socket_path_for_thread = socket_path.clone();

    std::thread::Builder::new()
        .name(format!("wl-{}", &display_name[..display_name.len().min(12)]))
        .spawn(move || {
            let Ok(mut display) = Display::<CompositorState>::new() else {
                warn!("failed to create Wayland Display");
                return;
            };
            let dh = display.handle();

            dh.create_global::<CompositorState, WlCompositor, _>(5, ());
            dh.create_global::<CompositorState, WlSubcompositor, _>(1, ());
            dh.create_global::<CompositorState, WlShm, _>(1, ());
            dh.create_global::<CompositorState, WlOutput, _>(3, ());
            dh.create_global::<CompositorState, WlSeat, _>(7, ());
            dh.create_global::<CompositorState, WlDataDeviceManager, _>(3, ());
            dh.create_global::<CompositorState, XdgWmBase, _>(4, ());
            dh.create_global::<CompositorState, ZxdgDecorationManagerV1, _>(1, ());
            dh.create_global::<CompositorState, WpCursorShapeManagerV1, _>(1, ());
            dh.create_global::<CompositorState, WpViewporter, _>(1, ());

            let mut state = CompositorState {
                dh,
                runtime_dir,
                output_scale,
                start_time: Instant::now(),
                next_id: 1,
                next_serial: 1,
                next_z_order: 1,
                pools: HashMap::new(),
                buffers: HashMap::new(),
                regions: HashMap::new(),
                surfaces: HashMap::new(),
                xdg_surface_to_surface_id: HashMap::new(),
                xdg_toplevel_to_surface_id: HashMap::new(),
                xdg_popup_to_surface_id: HashMap::new(),
                positioners: HashMap::new(),
                outputs: Vec::new(),
                pointers: Vec::new(),
                keyboards: Vec::new(),
                data_devices: Vec::new(),
                data_sources: HashMap::new(),
                data_offers: HashMap::new(),
                remote_clipboard: initial_clipboard.and_then(ClipboardEntry::from_update),
                pointer_entered_surface: None,
                keyboard_entered_surface: None,
                stream_mode: StreamMode::Auto,
                mapped_toplevels,
                outgoing_ctrl,
                outgoing_frames,
            };

            info!(socket = %socket_path_for_thread.display(), "Wayland session compositor running");

            loop {
                while let Ok(Some(stream)) = listener.accept() {
                    if let Err(err) =
                        display.handle().insert_client(stream, Arc::new(DummyClientData))
                    {
                        warn!(%err, "failed to insert Wayland client");
                    }
                }

                let mut channel_closed = false;
                let mut processed_input = false;
                loop {
                    match incoming.try_recv() {
                        Ok(msg) => {
                            processed_input = true;
                            state.handle_incoming_input(msg);
                        }
                        Err(mpsc::error::TryRecvError::Empty) => break,
                        Err(mpsc::error::TryRecvError::Disconnected) => {
                            channel_closed = true;
                            break;
                        }
                    }
                }
                if channel_closed {
                    break;
                }

                if let Err(err) = display.dispatch_clients(&mut state) {
                    warn!(%err, "Wayland dispatch error");
                }
                state.prune_dead_surfaces();
                if let Err(err) = display.flush_clients() {
                    warn!(%err, "Wayland flush error");
                }

                std::thread::sleep(if processed_input {
                    Duration::from_millis(1)
                } else {
                    Duration::from_millis(2)
                });
            }

            let _ = std::fs::remove_file(&socket_path_for_thread);
            info!(socket = %socket_path_for_thread.display(), "Wayland session compositor stopped");
        })?;

    Ok(socket_path)
}

// ============================================================================
// Wayland GlobalDispatch & Dispatch Implementations
// ============================================================================

impl GlobalDispatch<WlCompositor, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WlCompositor>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<WlCompositor, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlCompositor,
        request: wl_compositor::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_compositor::Request::CreateSurface { id } => {
                let surface_id = state.alloc_id();
                let wl_surface = data_init.init(id, surface_id);
                let mut entered = false;
                if let Some(surface_client) = wl_surface.client() {
                    state.outputs.retain(|o| o.is_alive());
                    for output in &state.outputs {
                        if output.client().is_some_and(|c| c.id() == surface_client.id()) {
                            wl_surface.enter(output);
                            entered = true;
                        }
                    }
                }
                state.surfaces.insert(
                    surface_id,
                    SurfaceState {
                        wl_surface,
                        pending_buffer: None,
                        current_scale: 1,
                        effective_scale: 1,
                        pending_damage: Vec::new(),
                        pending_callbacks: Vec::new(),
                        pending_window_geometry: None,
                        window_geometry: None,
                        pending_viewport_dst: None,
                        viewport_dst: None,
                        pending_input_region: None,
                        input_region: InputRegion::Infinite,
                        output_entered: entered,
                        last_size: None,
                        last_logical_size: None,
                        cached_bgra: None,
                        cached_pixel_format: "bgrx8",
                        min_size: (0, 0),
                        max_size: (0, 0),
                        is_toplevel: false,
                        is_cursor: false,
                        popup: None,
                        subsurface: None,
                        subsurface_pixels: None,
                        subsurface_dirty: false,
                        mapped: false,
                        initial_configure_sent: false,
                        title: String::new(),
                        app_id: String::new(),
                        xdg_surface: None,
                        xdg_toplevel: None,
                        video_encoder: None,
                        recent_large_commits: VecDeque::new(),
                        last_frame_was_video: false,
                        needs_full_lz4_refresh: false,
                    },
                );
            }
            wl_compositor::Request::CreateRegion { id } => {
                let region_id = state.alloc_id();
                data_init.init(id, region_id);
                state.regions.insert(region_id, RegionState::default());
            }
            _ => {}
        }
    }
}

impl Dispatch<WlRegion, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlRegion,
        request: wl_region::Request,
        &region_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_region::Request::Add {
                x,
                y,
                width,
                height,
            } => {
                if let Some(reg) = state.regions.get_mut(&region_id) {
                    reg.ops.push((true, x, y, width, height));
                }
            }
            wl_region::Request::Subtract {
                x,
                y,
                width,
                height,
            } => {
                if let Some(reg) = state.regions.get_mut(&region_id) {
                    reg.ops.push((false, x, y, width, height));
                }
            }
            wl_region::Request::Destroy => {
                state.regions.remove(&region_id);
            }
            _ => {}
        }
    }
}

impl Dispatch<WlSurface, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlSurface,
        request: wl_surface::Request,
        &surface_id: &u32,
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_surface::Request::Attach { buffer, .. } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_buffer = Some(buffer);
                }
            }
            wl_surface::Request::Damage { x, y, width, height } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_damage.push(DamageRect {
                        x,
                        y,
                        w: width,
                        h: height,
                        in_buffer_coords: false,
                    });
                }
            }
            wl_surface::Request::DamageBuffer { x, y, width, height } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_damage.push(DamageRect {
                        x,
                        y,
                        w: width,
                        h: height,
                        in_buffer_coords: true,
                    });
                }
            }
            wl_surface::Request::Frame { callback } => {
                let cb = data_init.init(callback, ());
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_callbacks.push(cb);
                }
            }
            wl_surface::Request::SetInputRegion { region } => {
                let next_region = match region {
                    Some(wl_reg) => {
                        let reg_id = *wl_reg.data::<u32>().unwrap_or(&0);
                        let cloned = state.regions.get(&reg_id).cloned().unwrap_or_default();
                        InputRegion::Region(cloned)
                    }
                    None => InputRegion::Infinite,
                };
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_input_region = Some(next_region);
                }
            }
            wl_surface::Request::SetBufferScale { scale } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.current_scale = scale.max(1) as u32;
                }
            }
            wl_surface::Request::Commit => {
                state.process_surface_commit(surface_id);
            }
            wl_surface::Request::Destroy => {
                if let Some(removed) = state.surfaces.remove(&surface_id)
                    && removed.mapped
                {
                    state.send_event(DataMessage::WindowClosed(WindowClosed { surface_id }));
                }
                state.sync_mapped_toplevel_count();
            }
            _ => {}
        }
    }
}

impl Dispatch<WlCallback, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        _resource: &WlCallback,
        _request: wl_callback::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
    }
}

impl GlobalDispatch<WlSubcompositor, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WlSubcompositor>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<WlSubcompositor, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlSubcompositor,
        request: wl_subcompositor::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        if let wl_subcompositor::Request::GetSubsurface {
            id,
            surface,
            parent,
        } = request
        {
            let surface_id = *surface.data::<u32>().unwrap_or(&0);
            let parent_surface_id = *parent.data::<u32>().unwrap_or(&0);
            let z_order = state.next_z_order;
            state.next_z_order += 1;
            data_init.init(id, surface_id);
            if let Some(s) = state.surfaces.get_mut(&surface_id) {
                s.subsurface = Some(SubsurfaceRole {
                    parent_surface_id,
                    x: 0,
                    y: 0,
                    sync: true,
                    z_order,
                });
            }
        }
    }
}

impl Dispatch<WlSubsurface, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlSubsurface,
        request: wl_subsurface::Request,
        &surface_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_subsurface::Request::SetPosition { x, y } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id)
                    && let Some(sub) = &mut s.subsurface
                {
                    sub.x = x;
                    sub.y = y;
                }
                if let Some((root_id, _, _)) = state.resolve_subsurface_root(surface_id)
                    && let Some(root) = state.surfaces.get_mut(&root_id)
                {
                    root.subsurface_dirty = true;
                }
            }
            wl_subsurface::Request::PlaceAbove { sibling } => {
                let sibling_id = *sibling.data::<u32>().unwrap_or(&0);
                let sibling_z = state
                    .surfaces
                    .get(&sibling_id)
                    .and_then(|s| s.subsurface.as_ref().map(|sub| sub.z_order))
                    .unwrap_or(0);
                state.next_z_order = state.next_z_order.max(sibling_z + 1);
                let new_z = state.next_z_order;
                state.next_z_order += 1;
                if let Some(s) = state.surfaces.get_mut(&surface_id)
                    && let Some(sub) = &mut s.subsurface
                {
                    sub.z_order = new_z;
                }
                if let Some((root_id, _, _)) = state.resolve_subsurface_root(surface_id)
                    && let Some(root) = state.surfaces.get_mut(&root_id)
                {
                    root.subsurface_dirty = true;
                }
            }
            wl_subsurface::Request::PlaceBelow { sibling } => {
                let sibling_id = *sibling.data::<u32>().unwrap_or(&0);
                let sibling_z = state
                    .surfaces
                    .get(&sibling_id)
                    .and_then(|s| s.subsurface.as_ref().map(|sub| sub.z_order))
                    .unwrap_or(0);
                if let Some(s) = state.surfaces.get_mut(&surface_id)
                    && let Some(sub) = &mut s.subsurface
                {
                    sub.z_order = sibling_z.saturating_sub(1);
                }
                if let Some((root_id, _, _)) = state.resolve_subsurface_root(surface_id)
                    && let Some(root) = state.surfaces.get_mut(&root_id)
                {
                    root.subsurface_dirty = true;
                }
            }
            wl_subsurface::Request::SetSync => {
                if let Some(s) = state.surfaces.get_mut(&surface_id)
                    && let Some(sub) = &mut s.subsurface
                {
                    sub.sync = true;
                }
            }
            wl_subsurface::Request::SetDesync => {
                if let Some(s) = state.surfaces.get_mut(&surface_id)
                    && let Some(sub) = &mut s.subsurface
                {
                    sub.sync = false;
                }
            }
            wl_subsurface::Request::Destroy => {
                let was_sync = state
                    .surfaces
                    .get(&surface_id)
                    .and_then(|s| s.subsurface.as_ref().map(|sub| sub.sync))
                    .unwrap_or(true);
                let root_to_repaint =
                    state.resolve_subsurface_root(surface_id).and_then(|(rid, _, _)| {
                        state
                            .surfaces
                            .get(&rid)
                            .and_then(|r| r.last_size.map(|(cw, ch)| (rid, cw, ch)))
                    });
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.subsurface = None;
                    s.subsurface_pixels = None;
                }
                if let Some((root_id, cw, ch)) = root_to_repaint {
                    if was_sync {
                        if let Some(root) = state.surfaces.get_mut(&root_id) {
                            root.subsurface_dirty = true;
                        }
                    } else {
                        let elapsed = state.elapsed_ms();
                        let _ = state.repaint_root_rect_from_cache(root_id, 0, 0, cw, ch, elapsed);
                    }
                }
            }
            _ => {}
        }
    }
}

impl GlobalDispatch<WlShm, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WlShm>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        let shm = data_init.init(resource, ());
        shm.format(wl_shm::Format::Argb8888);
        shm.format(wl_shm::Format::Xrgb8888);
    }
}

impl Dispatch<WlShm, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlShm,
        request: wl_shm::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        if let wl_shm::Request::CreatePool { id, fd, size } = request {
            let pool_id = state.alloc_id();
            data_init.init(id, pool_id);
            let file = File::from(fd);
            state.pools.insert(
                pool_id,
                Arc::new(ShmPoolData {
                    file,
                    size: AtomicUsize::new(size.max(0) as usize),
                }),
            );
        }
    }
}

impl Dispatch<WlShmPool, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlShmPool,
        request: wl_shm_pool::Request,
        &pool_id: &u32,
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_shm_pool::Request::CreateBuffer {
                id,
                offset,
                width,
                height,
                stride,
                format,
            } => {
                let buf_id = state.alloc_id();
                data_init.init(id, buf_id);
                let fmt = match format {
                    WEnum::Value(f) => f,
                    WEnum::Unknown(_) => wl_shm::Format::Xrgb8888,
                };
                if let Some(pool) = state.pools.get(&pool_id).cloned() {
                    state.buffers.insert(
                        buf_id,
                        ShmBufferInfo {
                            pool,
                            offset: offset.max(0) as usize,
                            width: width.max(0) as u32,
                            height: height.max(0) as u32,
                            stride: stride.max(0) as u32,
                            format: fmt,
                        },
                    );
                }
            }
            wl_shm_pool::Request::Resize { size } => {
                if let Some(pool) = state.pools.get(&pool_id) {
                    pool.size.store(size.max(0) as usize, Ordering::Relaxed);
                }
            }
            wl_shm_pool::Request::Destroy => {
                state.pools.remove(&pool_id);
            }
            _ => {}
        }
    }
}

impl Dispatch<WlBuffer, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlBuffer,
        request: wl_buffer::Request,
        &buf_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        if let wl_buffer::Request::Destroy = request {
            state.buffers.remove(&buf_id);
        }
    }
}

impl GlobalDispatch<WlOutput, ()> for CompositorState {
    fn bind(
        state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WlOutput>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        let output = data_init.init(resource, ());
        output.geometry(
            0,
            0,
            508,
            286,
            wl_output::Subpixel::Unknown,
            "Maxgus-mirror".to_string(),
            "macOS Retina".to_string(),
            wl_output::Transform::Normal,
        );
        output.mode(
            wl_output::Mode::Current | wl_output::Mode::Preferred,
            1440 * state.output_scale,
            900 * state.output_scale,
            60_000,
        );
        if output.version() >= 2 {
            output.scale(state.output_scale);
            output.done();
        }
        state.outputs.push(output);
    }
}

impl Dispatch<WlOutput, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        _resource: &WlOutput,
        _request: wl_output::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
    }
}

impl GlobalDispatch<WlSeat, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WlSeat>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        let seat = data_init.init(resource, ());
        seat.capabilities(wl_seat::Capability::Pointer | wl_seat::Capability::Keyboard);
        if seat.version() >= 2 {
            seat.name("maxgus-seat".to_string());
        }
    }
}

impl Dispatch<WlSeat, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlSeat,
        request: wl_seat::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_seat::Request::GetPointer { id } => {
                let ptr = data_init.init(id, ());
                state.pointers.push(ptr);
            }
            wl_seat::Request::GetKeyboard { id } => {
                let kbd = data_init.init(id, ());
                match create_keymap_fd(&state.runtime_dir) {
                    Ok((fd, size)) => {
                        let fd_ref: OwnedFd = fd;
                        kbd.keymap(wl_keyboard::KeymapFormat::XkbV1, fd_ref.as_fd(), size);
                    }
                    Err(err) => {
                        warn!(%err, "failed to create XKB keymap fd");
                    }
                }
                if kbd.version() >= 4 {
                    // Snappy client-side key repeat: 30 cps after 400ms delay.
                    kbd.repeat_info(30, 400);
                }
                state.keyboards.push(kbd);
            }
            _ => {}
        }
    }
}

impl Dispatch<WlPointer, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlPointer,
        request: wl_pointer::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        if let wl_pointer::Request::SetCursor { surface, .. } = request {
            match surface {
                None => {
                    state.send_event(DataMessage::CursorShape(CursorShape {
                        shape: "none".to_string(),
                    }));
                }
                Some(surf) => {
                    let sid = *surf.data::<u32>().unwrap_or(&0);
                    if let Some(s) = state.surfaces.get_mut(&sid) {
                        s.is_cursor = true;
                    }
                }
            }
        }
    }
}

impl Dispatch<WlKeyboard, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        _resource: &WlKeyboard,
        _request: wl_keyboard::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
    }
}

// ============================================================================
// Wayland Clipboard (`wl_data_device_manager` / `wl_data_device` / source / offer)
// ============================================================================

impl GlobalDispatch<WlDataDeviceManager, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WlDataDeviceManager>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<WlDataDeviceManager, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlDataDeviceManager,
        request: wl_data_device_manager::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_data_device_manager::Request::CreateDataSource { id } => {
                let source_id = state.alloc_id();
                data_init.init(id, source_id);
                state.data_sources.insert(source_id, Vec::new());
            }
            wl_data_device_manager::Request::GetDataDevice { id, .. } => {
                let dev = data_init.init(id, ());
                state.data_devices.push(dev);
            }
            _ => {}
        }
    }
}

impl Dispatch<WlDataSource, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlDataSource,
        request: wl_data_source::Request,
        &source_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_data_source::Request::Offer { mime_type } => {
                state
                    .data_sources
                    .entry(source_id)
                    .or_default()
                    .push(mime_type);
            }
            wl_data_source::Request::Destroy => {
                state.data_sources.remove(&source_id);
            }
            _ => {}
        }
    }
}

impl Dispatch<WlDataDevice, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlDataDevice,
        request: wl_data_device::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        if let wl_data_device::Request::SetSelection {
            source: Some(source),
            ..
        } = request
        {
            // Local Wayland app now owns the freshest selection; clear stale remote offer so
            // refocusing this window will not overwrite the user's new copy.
            state.remote_clipboard = None;

            let source_id = *source.data::<u32>().unwrap_or(&0);
            let offered = state
                .data_sources
                .get(&source_id)
                .cloned()
                .unwrap_or_default();

            if let Some((request_mime, normalized_mime)) = pick_preferred_mime(&offered)
                && let Ok((mut reader, writer)) = std::io::pipe()
            {
                let write_fd: OwnedFd = writer.into();
                source.send(request_mime, write_fd.as_fd());
                // Drop our copy of write_fd immediately so the reader sees EOF once the app finishes writing.
                drop(write_fd);

                let outgoing = state.outgoing_ctrl.clone();
                std::thread::spawn(move || {
                    let mut buf = Vec::new();
                    let mut limited = reader.by_ref().take((MAX_CLIPBOARD_BYTES + 1) as u64);
                    if limited.read_to_end(&mut buf).is_ok()
                        && !buf.is_empty()
                        && buf.len() <= MAX_CLIPBOARD_BYTES
                    {
                        if normalized_mime == "text/uri-list"
                            || normalized_mime == "x-special/gnome-copied-files"
                        {
                            let is_gnome = normalized_mime == "x-special/gnome-copied-files";
                            if let Some(paths) = parse_file_uris(&buf, is_gnome) {
                                // Share original Linux file URIs immediately with other Linux sessions
                                let staged_local = staged_files_from_paths(paths.clone());
                                let _ = outgoing.blocking_send(DataMessage::ClipboardUpdate(
                                    DataClipboardUpdate {
                                        mime_type: MIME_MAXGUS_STAGED_URIS.to_string(),
                                        data: staged_local.uri_list,
                                    },
                                ));

                                info!(
                                    files = paths.len(),
                                    "streaming Linux clipboard files -> macOS"
                                );
                                let stream_res = stream_paths_for_clipboard(
                                    &paths,
                                    MAX_STREAM_CLIPBOARD_BYTES,
                                    CLIPBOARD_CHUNK_SIZE,
                                    |mime, data| {
                                        outgoing
                                            .blocking_send(DataMessage::ClipboardUpdate(
                                                DataClipboardUpdate {
                                                    mime_type: mime,
                                                    data,
                                                },
                                            ))
                                            .map_err(|_| "clipboard channel closed".to_string())
                                    },
                                );
                                if let Err(err) = stream_res {
                                    warn!(%err, "cannot stream Linux clipboard files; falling back to plain path text");
                                    let fallback = paths
                                        .iter()
                                        .map(|p| p.to_string_lossy().into_owned())
                                        .collect::<Vec<_>>()
                                        .join("\n")
                                        .into_bytes();
                                    let _ = outgoing.blocking_send(DataMessage::ClipboardUpdate(
                                        DataClipboardUpdate {
                                            mime_type: "text/plain;charset=utf-8".to_string(),
                                            data: fallback,
                                        },
                                    ));
                                }
                            } else {
                                // Non-file URI (e.g. https:// link copied in a browser): relay as text
                                let _ = outgoing.blocking_send(DataMessage::ClipboardUpdate(
                                    DataClipboardUpdate {
                                        mime_type: "text/plain;charset=utf-8".to_string(),
                                        data: buf,
                                    },
                                ));
                            }
                        } else {
                            debug!(mime = %normalized_mime, bytes = buf.len(), "relaying Linux clipboard -> macOS");
                            let _ = outgoing.blocking_send(DataMessage::ClipboardUpdate(
                                DataClipboardUpdate {
                                    mime_type: normalized_mime,
                                    data: buf,
                                },
                            ));
                        }
                    }
                });
            }
        }
    }
}

impl Dispatch<WlDataOffer, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WlDataOffer,
        request: wl_data_offer::Request,
        &offer_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wl_data_offer::Request::Receive { mime_type, fd } => {
                if let Some(entry) = state.data_offers.get(&offer_id).cloned() {
                    let payload = entry.payload_for_mime(&mime_type);
                    std::thread::spawn(move || {
                        let mut file = File::from(fd);
                        let _ = file.write_all(&payload);
                    });
                }
            }
            wl_data_offer::Request::Destroy => {
                state.data_offers.remove(&offer_id);
            }
            _ => {}
        }
    }
}

// ============================================================================
// XDG Shell & Server-Side Decorations
// ============================================================================

impl GlobalDispatch<XdgWmBase, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<XdgWmBase>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<XdgWmBase, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &XdgWmBase,
        request: xdg_wm_base::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            xdg_wm_base::Request::CreatePositioner { id } => {
                let pos_id = state.alloc_id();
                data_init.init(id, pos_id);
                state.positioners.insert(pos_id, PositionerState::default());
            }
            xdg_wm_base::Request::GetXdgSurface { id, surface } => {
                let surface_id = *surface.data::<u32>().unwrap_or(&0);
                let xdg_id = state.alloc_id();
                let xdg_surface = data_init.init(id, xdg_id);
                state.xdg_surface_to_surface_id.insert(xdg_id, surface_id);
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.xdg_surface = Some(xdg_surface);
                }
            }
            _ => {}
        }
    }
}

impl Dispatch<XdgPositioner, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &XdgPositioner,
        request: xdg_positioner::Request,
        &pos_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            xdg_positioner::Request::SetSize { width, height } => {
                if let Some(p) = state.positioners.get_mut(&pos_id) {
                    p.width = width;
                    p.height = height;
                }
            }
            xdg_positioner::Request::SetAnchorRect { x, y, width, height } => {
                if let Some(p) = state.positioners.get_mut(&pos_id) {
                    p.anchor_x = x;
                    p.anchor_y = y;
                    p.anchor_w = width;
                    p.anchor_h = height;
                }
            }
            xdg_positioner::Request::SetAnchor { anchor } => {
                if let (Some(p), WEnum::Value(a)) = (state.positioners.get_mut(&pos_id), anchor) {
                    p.anchor = a;
                }
            }
            xdg_positioner::Request::SetGravity { gravity } => {
                if let (Some(p), WEnum::Value(g)) = (state.positioners.get_mut(&pos_id), gravity) {
                    p.gravity = g;
                }
            }
            xdg_positioner::Request::SetOffset { x, y } => {
                if let Some(p) = state.positioners.get_mut(&pos_id) {
                    p.offset_x = x;
                    p.offset_y = y;
                }
            }
            xdg_positioner::Request::Destroy => {
                state.positioners.remove(&pos_id);
            }
            _ => {}
        }
    }
}

impl Dispatch<XdgSurface, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        resource: &XdgSurface,
        request: xdg_surface::Request,
        &xdg_id: &u32,
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        let Some(&surface_id) = state.xdg_surface_to_surface_id.get(&xdg_id) else {
            return;
        };
        match request {
            xdg_surface::Request::GetToplevel { id } => {
                let toplevel_id = state.alloc_id();
                let toplevel = data_init.init(id, toplevel_id);
                state.xdg_toplevel_to_surface_id.insert(toplevel_id, surface_id);
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.is_toplevel = true;
                    s.xdg_toplevel = Some(toplevel);
                    // Reset configure/mapped state so apps like LibreOffice that destroy and
                    // recreate an xdg_toplevel on the same wl_surface receive a fresh initial configure.
                    s.initial_configure_sent = false;
                    s.mapped = false;
                }
            }
            xdg_surface::Request::GetPopup {
                id,
                parent,
                positioner,
            } => {
                let popup_id = state.alloc_id();
                let popup = data_init.init(id, popup_id);
                state.xdg_popup_to_surface_id.insert(popup_id, surface_id);

                let parent_surface_id = parent
                    .as_ref()
                    .and_then(|p| p.data::<u32>())
                    .and_then(|parent_xdg_id| state.xdg_surface_to_surface_id.get(parent_xdg_id))
                    .copied()
                    .or(state.keyboard_entered_surface)
                    .or(state.pointer_entered_surface)
                    .unwrap_or(1);

                let pos_id = *positioner.data::<u32>().unwrap_or(&0);
                let pos = state
                    .positioners
                    .get(&pos_id)
                    .copied()
                    .unwrap_or_default();
                let (x, y, w, h) = pos.compute_rect();

                let serial = state.next_serial();
                popup.configure(x, y, w, h);
                resource.configure(serial);

                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.popup = Some(PopupRole {
                        parent_surface_id,
                        x,
                        y,
                        width: w.max(1) as u32,
                        height: h.max(1) as u32,
                        xdg_popup: popup,
                    });
                    s.initial_configure_sent = true;
                }
            }
            xdg_surface::Request::SetWindowGeometry {
                x,
                y,
                width,
                height,
            } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_window_geometry = Some((x, y, width, height));
                }
            }
            xdg_surface::Request::Destroy => {
                state.xdg_surface_to_surface_id.remove(&xdg_id);
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.xdg_surface = None;
                    s.initial_configure_sent = false;
                }
            }
            _ => {}
        }
    }
}

impl Dispatch<XdgToplevel, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &XdgToplevel,
        request: xdg_toplevel::Request,
        &toplevel_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        let Some(&surface_id) = state.xdg_toplevel_to_surface_id.get(&toplevel_id) else {
            return;
        };
        match request {
            xdg_toplevel::Request::SetTitle { title } => {
                let mapped = if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.title = title.clone();
                    s.mapped
                } else {
                    false
                };
                if mapped {
                    state.send_event(DataMessage::WindowMetadata(WindowMetadata {
                        surface_id,
                        title: Some(title),
                        app_id: None,
                    }));
                }
            }
            xdg_toplevel::Request::SetAppId { app_id } => {
                let mapped = if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.app_id = app_id.clone();
                    s.mapped
                } else {
                    false
                };
                if mapped {
                    state.send_event(DataMessage::WindowMetadata(WindowMetadata {
                        surface_id,
                        title: None,
                        app_id: Some(app_id),
                    }));
                }
            }
            xdg_toplevel::Request::SetMinSize { width, height } => {
                let hints = if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.min_size = (width.max(0) as u32, height.max(0) as u32);
                    Some(WindowHints {
                        surface_id,
                        min_width: s.min_size.0,
                        min_height: s.min_size.1,
                        max_width: s.max_size.0,
                        max_height: s.max_size.1,
                    })
                } else {
                    None
                };
                if let Some(h) = hints {
                    state.send_event(DataMessage::WindowHints(h));
                }
            }
            xdg_toplevel::Request::SetMaxSize { width, height } => {
                let hints = if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.max_size = (width.max(0) as u32, height.max(0) as u32);
                    Some(WindowHints {
                        surface_id,
                        min_width: s.min_size.0,
                        min_height: s.min_size.1,
                        max_width: s.max_size.0,
                        max_height: s.max_size.1,
                    })
                } else {
                    None
                };
                if let Some(h) = hints {
                    state.send_event(DataMessage::WindowHints(h));
                }
            }
            xdg_toplevel::Request::SetMaximized => {
                if let Some(s) = state.surfaces.get(&surface_id)
                    && s.initial_configure_sent
                {
                    state.send_toplevel_configure(surface_id, 1440, 900, true);
                }
            }
            xdg_toplevel::Request::Destroy => {
                state.xdg_toplevel_to_surface_id.remove(&toplevel_id);
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.xdg_toplevel = None;
                    s.is_toplevel = false;
                    s.initial_configure_sent = false;
                    if s.mapped {
                        s.mapped = false;
                        state.send_event(DataMessage::WindowClosed(WindowClosed { surface_id }));
                    }
                }
                state.sync_mapped_toplevel_count();
            }
            _ => {}
        }
    }
}

impl Dispatch<XdgPopup, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        resource: &XdgPopup,
        request: xdg_popup::Request,
        &popup_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        let Some(&surface_id) = state.xdg_popup_to_surface_id.get(&popup_id) else {
            return;
        };
        match request {
            xdg_popup::Request::Reposition { positioner, token } => {
                let pos_id = *positioner.data::<u32>().unwrap_or(&0);
                let pos = state
                    .positioners
                    .get(&pos_id)
                    .copied()
                    .unwrap_or_default();
                let (x, y, w, h) = pos.compute_rect();
                let serial = state.next_serial();
                resource.repositioned(token);
                resource.configure(x, y, w, h);
                let mut reposition_event = None;
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    if let Some(p) = &mut s.popup {
                        p.x = x;
                        p.y = y;
                        p.width = w.max(1) as u32;
                        p.height = h.max(1) as u32;
                        if s.mapped {
                            reposition_event = Some(PopupOpened {
                                surface_id,
                                parent_surface_id: p.parent_surface_id,
                                x,
                                y,
                                width: p.width,
                                height: p.height,
                            });
                        }
                    }
                    if let Some(xdg_surface) = &s.xdg_surface {
                        xdg_surface.configure(serial);
                    }
                }
                if let Some(ev) = reposition_event {
                    state.send_event(DataMessage::PopupOpened(ev));
                }
            }
            xdg_popup::Request::Destroy => {
                state.xdg_popup_to_surface_id.remove(&popup_id);
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.popup = None;
                    if s.mapped {
                        s.mapped = false;
                        state.send_event(DataMessage::WindowClosed(WindowClosed { surface_id }));
                    }
                }
            }
            _ => {}
        }
    }
}

// ============================================================================
// Cursor Shape Protocol (`wp_cursor_shape_manager_v1`)
// ============================================================================

impl GlobalDispatch<WpCursorShapeManagerV1, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WpCursorShapeManagerV1>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<WpCursorShapeManagerV1, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        _resource: &WpCursorShapeManagerV1,
        request: wp_cursor_shape_manager_v1::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        if let wp_cursor_shape_manager_v1::Request::GetPointer {
            cursor_shape_device,
            ..
        } = request
        {
            data_init.init(cursor_shape_device, ());
        }
    }
}

impl Dispatch<WpCursorShapeDeviceV1, ()> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WpCursorShapeDeviceV1,
        request: wp_cursor_shape_device_v1::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        if let wp_cursor_shape_device_v1::Request::SetShape { shape, .. } = request {
            let name = match shape {
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Pointer) => "pointer",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Text)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::VerticalText) => "text",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::EwResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::EResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::WResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::ColResize) => "ew-resize",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::NsResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::NResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::SResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::RowResize) => "ns-resize",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::NwseResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::NwResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::SeResize) => "nwse-resize",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::NeswResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::NeResize)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::SwResize) => "nesw-resize",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Grab) => "grab",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Grabbing) => "grabbing",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Move)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::AllScroll) => "move",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Crosshair) => "crosshair",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::NotAllowed)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::NoDrop) => "not-allowed",
                WEnum::Value(wp_cursor_shape_device_v1::Shape::Wait)
                | WEnum::Value(wp_cursor_shape_device_v1::Shape::Progress) => "wait",
                _ => "default",
            };
            state.send_event(DataMessage::CursorShape(CursorShape {
                shape: name.to_string(),
            }));
        }
    }
}

impl GlobalDispatch<ZxdgDecorationManagerV1, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<ZxdgDecorationManagerV1>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<ZxdgDecorationManagerV1, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        _resource: &ZxdgDecorationManagerV1,
        request: zxdg_decoration_manager_v1::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        if let zxdg_decoration_manager_v1::Request::GetToplevelDecoration { id, .. } = request {
            let deco = data_init.init(id, ());
            deco.configure(zxdg_toplevel_decoration_v1::Mode::ServerSide);
        }
    }
}

impl Dispatch<ZxdgToplevelDecorationV1, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        resource: &ZxdgToplevelDecorationV1,
        request: zxdg_toplevel_decoration_v1::Request,
        _data: &(),
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        if matches!(
            request,
            zxdg_toplevel_decoration_v1::Request::SetMode { .. }
                | zxdg_toplevel_decoration_v1::Request::UnsetMode
        ) {
            resource.configure(zxdg_toplevel_decoration_v1::Mode::ServerSide);
        }
    }
}

// ============================================================================
// Viewporter Protocol (`wp_viewporter` / `wp_viewport`)
// ============================================================================

impl GlobalDispatch<WpViewporter, ()> for CompositorState {
    fn bind(
        _state: &mut Self,
        _dh: &DisplayHandle,
        _client: &Client,
        resource: New<WpViewporter>,
        _global_data: &(),
        data_init: &mut DataInit<'_, Self>,
    ) {
        data_init.init(resource, ());
    }
}

impl Dispatch<WpViewporter, ()> for CompositorState {
    fn request(
        _state: &mut Self,
        _client: &Client,
        _resource: &WpViewporter,
        request: wp_viewporter::Request,
        _data: &(),
        _dh: &DisplayHandle,
        data_init: &mut DataInit<'_, Self>,
    ) {
        if let wp_viewporter::Request::GetViewport { id, surface } = request {
            let surface_id = *surface.data::<u32>().unwrap_or(&0);
            data_init.init(id, surface_id);
        }
    }
}

impl Dispatch<WpViewport, u32> for CompositorState {
    fn request(
        state: &mut Self,
        _client: &Client,
        _resource: &WpViewport,
        request: wp_viewport::Request,
        &surface_id: &u32,
        _dh: &DisplayHandle,
        _data_init: &mut DataInit<'_, Self>,
    ) {
        match request {
            wp_viewport::Request::SetDestination { width, height } => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    if width > 0 && height > 0 {
                        s.pending_viewport_dst = Some(Some((width as u32, height as u32)));
                    } else {
                        s.pending_viewport_dst = Some(None);
                    }
                }
            }
            wp_viewport::Request::Destroy => {
                if let Some(s) = state.surfaces.get_mut(&surface_id) {
                    s.pending_viewport_dst = Some(None);
                    s.viewport_dst = None;
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn damage_rect_clips_to_csd_window_geometry_crop() {
        // Buffer has a 52px shadow margin around a 1280x720 window (crop at 52, 46).
        let rects = [
            // Shadow-only damage outside the visible crop -> ignored
            DamageRect { x: 0, y: 0, w: 40, h: 40, in_buffer_coords: true },
            // Damage overlapping left edge of visible window
            DamageRect { x: 40, y: 100, w: 100, h: 50, in_buffer_coords: true },
        ];
        let clipped = union_damage_rect_in_crop(&rects, 52, 46, 1280, 720);
        assert_eq!(clipped, Some((0, 54, 88, 50)));

        let shadow_only = [DamageRect { x: 0, y: 0, w: 50, h: 50, in_buffer_coords: true }];
        assert_eq!(union_damage_rect_in_crop(&shadow_only, 52, 46, 1280, 720), None);
    }

    #[test]
    fn viewport_scaled_toplevel_does_not_crop_to_top_left_quadrant() {
        // Chromium / Microsoft Edge attaches a 2x physical buffer (2860x1652) with buffer_scale=1,
        // wp_viewport.set_destination(1430, 826), and xdg_surface.set_window_geometry(0, 0, 1430, 826).
        let (cx, cy, cw, ch) = visible_rect_for_geometry(Some((0, 0, 1430, 826)), 2860, 1652, 2.0, 2.0);
        assert_eq!((cx, cy, cw, ch), (0, 0, 2860, 1652));
    }

    #[test]
    fn subsurface_scaling_respects_viewport_and_avoids_double_scaling_hidpi() {
        // Case 1: wp_viewport destination explicitly sets logical size 1400x800 on 2x root -> 2800x1600.
        let sub_vp = CommittedSubsurface {
            width: 2800,
            height: 1600,
            scale: 1,
            viewport_dst: Some((1400, 800)),
            pixels: Arc::new(Vec::new()),
        };
        assert_eq!(
            subsurface_target_size_in_root_pixels(&sub_vp, 2800, 1600, 2),
            (2800, 1600)
        );

        // Case 2: HiDPI subsurface without wp_viewport or set_buffer_scale(2) (Firefox MozContainer).
        let sub_hidpi = CommittedSubsurface {
            width: 3600,
            height: 2072,
            scale: 1,
            viewport_dst: None,
            pixels: Arc::new(Vec::new()),
        };
        assert_eq!(
            subsurface_target_size_in_root_pixels(&sub_hidpi, 3600, 2072, 2),
            (3600, 2072)
        );

        // Case 3: Genuine 1x small subsurface inside a 2x root scales up 2x.
        let sub_1x = CommittedSubsurface {
            width: 320,
            height: 200,
            scale: 1,
            viewport_dst: None,
            pixels: Arc::new(Vec::new()),
        };
        assert_eq!(
            subsurface_target_size_in_root_pixels(&sub_1x, 2800, 1600, 2),
            (640, 400)
        );
    }

    #[test]
    fn transparent_subsurface_blends_over_cached_parent_pixels() {
        // Parent 4x2 BGRA buffer filled with crisp white address-bar text pixels (255,255,255,255)
        let mut cache = None;
        let parent_white = vec![255u8; 4 * 2 * 4];
        update_cached_bgra(&mut cache, 4, 2, 0, 0, 4, 2, &parent_white);

        // Subsurface covers 4x2: top row is transparent cutout (0,0,0,0), bottom row is dark opaque (20,30,40,255)
        let mut sub_px = vec![0u8; 4 * 2 * 4];
        for col in 0..4 {
            let idx = (4 + col) * 4;
            sub_px[idx..idx + 4].copy_from_slice(&[20, 30, 40, 255]);
        }
        let sub = CommittedSubsurface {
            width: 4,
            height: 2,
            scale: 1,
            viewport_dst: None,
            pixels: Arc::new(sub_px),
        };

        let mut composited = extract_cached_bgra_rect(&cache, 4, 2, 0, 0, 4, 2).expect("cached");
        overlay_subsurfaces_onto_rect(&mut composited, 0, 0, 4, 2, 4, 2, 1, 0, 0, &[(0, 0, sub)]);

        // Top row preserved parent's white text instead of turning black
        assert_eq!(&composited[0..4], &[255, 255, 255, 255]);
        // Bottom row shows the opaque dropdown subsurface
        assert_eq!(&composited[4 * 4..5 * 4], &[20, 30, 40, 255]);
    }

    #[test]
    fn region_state_supports_add_subtract_and_empty_passthrough() {
        let empty = RegionState::default();
        assert!(empty.is_empty());
        assert!(!empty.contains(10.0, 10.0));

        let mut bubble = RegionState::default();
        bubble.ops.push((true, 0, 0, 320, 240));
        bubble.ops.push((false, 280, 0, 40, 40));
        assert!(!bubble.is_empty());
        assert!(bubble.contains(160.0, 180.0));
        assert!(!bubble.contains(290.0, 10.0));
        assert!(!bubble.contains(400.0, 100.0));

        assert!(!InputRegion::Infinite.is_empty());
        assert!(InputRegion::Infinite.contains(999.0, 999.0));
        assert!(InputRegion::Region(empty).is_empty());
    }
}
