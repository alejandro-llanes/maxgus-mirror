# Maxgus-mirror v1.0.0 — System Architecture Specification

## 1. Overview

**Maxgus-mirror** is a native **macOS** application client (written in **Swift 6**) paired with a companion **Linux** user daemon and system tray (written in **Rust**) that stream individual Linux Wayland GUI applications onto macOS as native rootless windows.

Unlike traditional remote-desktop tools (VNC/RDP) or SSH-tunneled proxies (`waypipe`), **Maxgus-mirror** runs a headless per-session Wayland compositor on Linux and communicates with macOS over **five independent, zero-trust mTLS QUIC/UDP connections** on a single UDP port (`9443/udp`):

1. **Control & Display Plane (`maxgus-mirror/1`):** Control Plane RPCs (app discovery, icons, launch/kill, clipboard) and multiplexed per-app frame streams (lossless LZ4 + hardware-accelerated H.264/HEVC).
2. **Dedicated Low-Latency Input (`maxgus-mirror-input/1`):** Isolated QUIC/UDP socket and congestion window exclusively for keyboard, pointer, scroll, focus, and window-configure events.
3. **Bidirectional MacBook Audio (`maxgus-mirror-audio/1`):** Optional 48 kHz PCM bridge linking Linux PipeWire virtual speakers & microphone to chosen macOS CoreAudio devices.
4. **Virtual MacBook Camera (`maxgus-mirror-camera/1`):** Optional low-latency MJPEG webcam bridge from macOS `AVFoundation` into a Linux PipeWire virtual camera (`Video/Source`, default) and/or `v4l2loopback` (`/dev/video*`).
5. **Shared Local Folders (`maxgus-mirror-fs/1`):** Optional unprivileged Linux FUSE3 virtual filesystem (`~/MacShared/<FolderName>`) backed by sandboxed macOS POSIX RPCs so Linux apps (e.g., LibreOffice Calc, Dolphin, VS Code) open and save directly to local Mac directories.

A sixth ALPN (`maxgus-mirror-pair/1`) handles one-time zero-trust certificate pairing (via one-click Linux tray approval or a 5-minute single-use token).

---

## 2. High-Level System Architecture

```text
+-----------------------------------------------------------------------------+
| Maxgus-mirror macOS Client (Swift 6 · macOS 15+)                            |
|  +---------------------------+  +----------------------------------------+  |
|  | Multi-Server Launcher UI  |  | Native Rootless Window Compositor      |  |
|  | • SwiftUI + AppKit        |  | • xdg_toplevel -> NSWindow             |  |
|  | • Multi-host sidebar      |  | • xdg_popup -> borderless NSPanel      |  |
|  | • Catalog, icons, search  |  | • Metal (MTLTexture) + VideoToolbox    |  |
|  | • Audio/Camera/FS panels  |  | • NSEvent -> evdev/xkbcommon + cursor  |  |
|  +-------------+-------------+  +-------------------+--------------------+  |
|                |                                    |                       |
|  +-------------+------------------------------------+--------------------+  |
|  | Media & Storage Bridges                                               |  |
|  | • CoreAudio (MacAudioBridge)   • AVFoundation (MacCameraBridge)       |  |
|  | • Sandboxed POSIX Folder Provider (LocalFolderShareProvider)          |  |
|  +----------------------------------+------------------------------------+  |
|                                     |                                       |
|  +----------------------------------+------------------------------------+  |
|  | Transport Layer (Network.framework · NWProtocolQUIC · TLS 1.3 + mTLS) |  |
|  | • P-256 PKCS#10 CSR pairing · in-memory PKCS#12 + strict Host-CA pin  |  |
|  +----------------------------------+------------------------------------+  |
+-------------------------------------|---------------------------------------+
                                      |
   ═══ 5 Independent mTLS QUIC/UDP Connections (Port 9443/udp · BBR) ═══
     ├── maxgus-mirror/1        (Control Plane Stream 0 + App Streams 1..N)
     ├── maxgus-mirror-input/1  (Dedicated Low-Latency Input + Coalescing)
     ├── maxgus-mirror-audio/1  (48 kHz Stereo Out + Mono Mic PCM)
     ├── maxgus-mirror-camera/1 (Low-Latency MJPEG Camera Stream)
     └── maxgus-mirror-fs/1     (CBOR POSIX RPC <-> Linux FUSE3 Mount)
                                      |
+-------------------------------------|---------------------------------------+
| Linux Host — Maxgus-mirror Daemon & System Tray (Rust · systemd --user)     |
|  +----------------------------------+------------------------------------+  |
|  | maxgus-mirror-daemon (quinn + rustls + tokio)                         |  |
|  | • XDG .desktop Discovery + Icon Cache + ExportPolicy Enforcement      |  |
|  | • Headless Wayland Compositor (wayland-server 0.31) per App Session   |  |
|  | • Auto LZ4 / H.264 / H.265 Video Encoder (NVENC / VA-API / libx264/5) |  |
|  | • PipeWire Virtual Audio + PipeWire/v4l2loopback Virtual Camera       |  |
|  | • Pure-Rust FUSE3 Shared Folder Mount (fuser + fusermount3)           |  |
|  +-------------+------------------------------------+--------------------+  |
|                |                                    |                       |
|  +-------------+-------------+  +-------------------+--------------------+  |
|  | Isolated App Sessions     |  | maxgus-mirror-tray (ksni + zbus)       |  |
|  | • Transient systemd scope |  | • Unix Admin IPC (admin.sock)          |  |
|  | • WAYLAND_DISPLAY=maxgus… |  | • One-click Pairing Accept/Deny        |  |
|  | • PULSE_SINK/SOURCE env   |  | • Pause/Resume/Restart/Quit            |  |
|  | • ~/MacShared FUSE3 mount |  | • Qt6/Zenity Export Policy Picker      |  |
|  +---------------------------+  +----------------------------------------+  |
+-----------------------------------------------------------------------------+
```

---

## 3. Transport, Multiplexing & Zero-Trust Security

### 3.1. TLS 1.3 + Mutual TLS (mTLS) & Host PKI
- **Per-Host Local CA:** On first run, `maxgus-mirror-daemon` generates an ECDSA P-256 Host CA and server certificate (with configured SANs) in `~/.config/maxgus-mirror/` with `0600` permissions.
- **Strict Client Authentication:** Every operational ALPN (`maxgus-mirror/1`, `-input/1`, `-audio/1`, `-camera/1`, `-fs/1`) enforces mTLS via `rustls::server::WebPkiClientVerifier`; unauthenticated peers are immediately rejected with error code `401`.
- **Strict Host-CA Pinning:** macOS verifies the server certificate exclusively against the pinned Host CA (`SecTrustSetAnchorCertificatesOnly(trust, true)`).
- **Keychain-Free In-Memory Identity Loading on macOS:** Client P-256 keys are generated via `CryptoKit`, paired via PKCS#10 CSR, and persisted per host in `0600` `~/Library/Application Support/MaxgusMirror/hosts/<host>/identity.p12`. Identities are loaded strictly in-memory (`kSecImportToMemoryOnly: true`) so ad-hoc signed releases and `mxmcli` share credentials cleanly without macOS Login Keychain ACL dialogs.

### 3.2. Pairing Workflows (`maxgus-mirror-pair/1`)
1. **One-Click Interactive Tray Approval:** macOS submits a PKCS#10 CSR with token `"APPROVE"`. The daemon forwards the client name, remote address, and CSR SHA-256 fingerprint over the local Unix Admin IPC socket to `maxgus-mirror-tray`, which displays a desktop notification and native Qt6/Zenity confirmation dialog. Clicking **Accept Pairing** signs and returns the client certificate + Host CA.
2. **Single-Use CLI Token (Headless / SSH):** Running `maxgus-mirror-daemon pair` (or clicking **Generate Pairing Token** in the tray) mints a 5-minute single-use `XXXX-XXXX-XXXX-XXXX` token. Entering the token in macOS (with optional server SHA-256 verification) completes the CSR exchange.

### 3.3. Five-Connection QUIC/UDP Architecture (BBR)
Using QUIC (`quinn` on Linux, `NWProtocolQUIC` on macOS) with **BBR** congestion control and strict stream priority (`send_fairness(false)`) eliminates head-of-line blocking both within and across channels:
- **`maxgus-mirror/1`:** Control Plane (Stream 0, priority 10) + per-app Wayland Data Plane (Streams 1..N, priority 0). Inside each session, reliable control events (`WindowOpened`, `WindowClosed`, `PopupOpened`, `CursorShape`, `ClipboardUpdate`, `SessionExited`) travel on a dedicated channel (`cap=64`) separated from bounded frame updates (`cap=6`) to prevent FIFO bufferbloat. Stale queued frames overtaken by `WindowClosed` are dropped before transmission so dismissed dialogs never resurrect as phantom windows.
- **`maxgus-mirror-input/1`:** Independent UDP socket and congestion window for pointer/keyboard/scroll events with client-side `PointerMotion` coalescing so interactive input remains instantaneous during high-motion video or file bursts.
- **`maxgus-mirror-audio/1`:** Lightweight binary packet stream (`u8 kind || u32_be len || payload`) carrying 48 kHz S16LE stereo Linux output (`maxgus_mirror_out` → macOS CoreAudio output) and 48 kHz S16LE mono macOS microphone input (macOS CoreAudio input → `maxgus_mirror_mic`) with bounded jitter queues.
- **`maxgus-mirror-camera/1`:** Single-slot coalesced MJPEG stream from macOS `AVFoundation` into Linux GStreamer (`appsrc → jpegdec → videoconvert → pipewiresink` and/or `v4l2sink`), dropping stale frames rather than queuing latency.
- **`maxgus-mirror-fs/1`:** Dedicated CBOR RPC stream connecting the Linux FUSE3 virtual filesystem to the macOS sandboxed folder provider so large file transfers never impact UI responsiveness.

---

## 4. Wire Protocols (RFC 8949 CBOR)

All structured planes use deterministic length-prefixed **CBOR** framing (`u32_be(payload_len) || cbor(...)`, max frame size `64 MiB`), implemented with `ciborium` + `serde_bytes` in Rust (`maxgus-protocol`) and a pure-Swift codec in `MaxgusProtocol` with cross-language golden wire tests:

- **Control Plane (`protocol/control-plane.cddl`):** `Hello`/`HelloAck` (capability negotiation: `wl_shm_lz4`, `video_h264`, `video_hevc`, `encoder:*`, `dedicated_input_connection`, `interactive_pairing`, `audio_pipewire`, `camera_pipewire`, `camera_v4l2`, `fs_fuse`), `Heartbeat`/`HeartbeatAck`, `ListApps`/`AppCatalog`, `GetAppIcon`/`AppIcon`, `LaunchApp`/`LaunchAppResponse`, `KillApp`/`KillAppResponse`, `ClipboardUpdate`, and `Error`.
- **Data Plane (`protocol/data-plane.cddl`):** `AttachSession`, `AttachInput`, `ConfigureWindow`, `CloseWindow`, `WindowFocus`, `PointerMotion`, `PointerLeave`, `PointerButton`, `PointerAxis`, `KeyboardKey`, `KeyboardModifiers`, `SetStreamMode`, bidirectional `ClipboardUpdate`, `SessionReady`, `WindowOpened`, `PopupOpened`, `WindowMetadata`, `WindowHints`, `CursorShape`, `WindowClosed`, `FrameUpdate` (LZ4 damage rect), `VideoFrame` (Annex-B H.264/HEVC), `SessionExited`, and `DataError`.
- **Shared Folder Plane (`fs_plane.rs` / `FsPlane.swift`):** `FsMountConfig`/`FsMountStatus` handshake followed by `req_id`-correlated `FsRequestEnvelope`/`FsResponseEnvelope` RPCs (`Lookup`, `GetAttr`, `SetAttr`, `ReadDir`, `Open`, `Create`, `Read`, `Write`, `Flush`, `Fsync`, `Release`, `Mkdir`, `Unlink`, `Rmdir`, `Rename`, `Readlink`, `Symlink`, `StatFs`) using portable boolean open flags and portable errno strings to eliminate Linux↔Darwin constant mismatches.

---

## 5. Linux Host Components (`systemd --user`, Rust)

### 5.1. Application Discovery & Export Policy (`maxgus-discovery`)
- Scans XDG application directories (`/usr/share/applications`, `/usr/local/share/applications`, `~/.local/share/applications`, Flatpak/Snap exports), strips `.desktop` field codes (`%u`, `%U`, `%f`, `%F`, etc.), and resolves icons against the active icon theme (rasterizing SVGs to Retina PNGs with caching).
- Persists user-selected category and per-application allow/deny overrides in `~/.config/maxgus-mirror/export-policy.json`, enforced live on both `ListApps` and `LaunchApp`.

### 5.2. Headless Wayland Compositor & Session Isolation (`maxgus-wayland`)
- **Isolated Sockets & Transient Scopes:** Each `LaunchApp` binds a unique `$XDG_RUNTIME_DIR/maxgus-wl-<uuid>.sock`, spawns the app inside a transient `systemd-run --user --scope` unit, and overwrites `WAYLAND_DISPLAY` (plus `QT_QPA_PLATFORM=wayland`, `GDK_BACKEND=wayland`, `MOZ_ENABLE_WAYLAND=1`, `--enable-features=PipeWireCamera` for Chromium/Edge, and direct-fork KDE/GTK env vars so opening files/URLs from Dolphin launches child viewers inside the same mirrored Wayland session). Sessions remain alive while any child `mapped_toplevels > 0`.
- **Wayland Protocols Implemented:** `wl_compositor`, `wl_subcompositor` (`wl_subsurface` with `SetSync`/`SetDesync` default-sync semantics, `PlaceAbove`/`PlaceBelow` deterministic Z-order, and alpha blending over cached parent BGRA pixels for transparent overlays like Chromium's omnibox), `wl_shm`, `wl_output` (1440×900 HiDPI), `wl_seat` (`wl_keyboard` with compiled `xkbcommon` keymap, `wl_pointer`, `wl_data_device_manager` clipboard), `xdg_wm_base` (`xdg_surface`, `xdg_toplevel`, `xdg_popup`, `xdg_positioner`), `wp_viewporter` (accurate HiDPI crop & damage scaling), and `wp_cursor_shape_v1`.
- **Hybrid Rendering & Encoding Pipeline:**
  - **Lossless LZ4 (`wl_shm`):** Tracks cropped `wl_surface.damage` regions, composites child subsurfaces, and compresses BGRA/BGRX deltas with `lz4_flex`.
  - **Hardware/Low-Latency Video (`H.264` & `H.265/HEVC`):** Auto-detects best encoder per codec (**NVENC** → **VA-API** → multi-threaded sliced zerolatency `libx264`/`libx265`) via a non-blocking single-slot mailbox so encoding never stalls the Wayland event loop. In **Auto** mode, full-window motion promotes smoothly to H.264 and transitions cleanly back to a full-frame LZ4 snapshot when motion settles.

### 5.3. PipeWire Audio, Virtual Camera & FUSE3 Shared Folders
- **Audio (`audio.rs`):** Creates `maxgus_mirror_out` (`module-null-sink`) and `maxgus_mirror_mic` (`module-pipewire-source` / `module-null-sink` remap) via `pactl`, streams PCM via `pw-cat`/`parec`/`pacat`, injects `PULSE_SINK` / `PULSE_SOURCE` into newly launched apps, and unloads modules on disconnect.
- **Camera (`camera.rs`):** Launches GStreamer pipelines targeting **PipeWire `Video/Source`** (`pipewiresink`, zero root/setup, default), **`v4l2loopback`** (`/dev/video*`), or **both** simultaneously via `tee`.
- **Shared Folders (`fs_share.rs`):** Uses pure-Rust `fuser 0.15` (`default-features = false`, zero `libfuse-devel` C dependency) with `/dev/fuse` + setuid `fusermount3` to mount macOS folders at `~/MacShared/<FolderName>`. Coordinates exclusive mount ownership across rapid reconnects/reconfigurations via `ActiveFsMounts`, preserves open inodes across directory renames, maps all presented files to the Linux user's own `uid`/`gid`, and cleanly unmounts on disconnect. (`NoNewPrivileges` is intentionally omitted from `maxgus-mirror.service` so `fusermount3` can mount unprivileged.)

### 5.4. System Tray & Unix Admin IPC (`maxgus-tray`, `admin.rs`)
- Pure-Rust `StatusNotifierItem` tray icon (`ksni` + `zbus`) communicating with the daemon over `$XDG_RUNTIME_DIR/maxgus-mirror-admin.sock`.
- Supports live status indicators (running / paused / pending pairing / stopped), Pause/Resume, Restart, Quit, one-click Pairing Accept/Deny, token generation, category toggles, and launching a searchable Qt6 (`PySide6`) / `zenity` Exported Applications selector inheriting desktop `WAYLAND_DISPLAY`/`DISPLAY` via `systemd --user`.

---

## 6. macOS Client (`Maxgus-mirror.app` & `mxmcli`, Swift 6)

- **Multi-Server Workspace (`MaxgusMirrorApp`):** SwiftUI + AppKit application supporting multiple saved Linux hosts (`~/Library/Application Support/MaxgusMirror/servers.json`), live RTT/codec/channel telemetry pills, category filters, grid/list app launcher, running-session sidebar, and an Inspector for Stream Mode, Clipboard & `⌘→Ctrl` mapping, CoreAudio devices, AVFoundation camera, and Shared Local Folders (`NSOpenPanel`, per-folder `R/W` & `R/O` controls).
- **Rootless Metal + VideoToolbox Renderer (`MaxgusCompositor`):**
  - Maps each `xdg_toplevel` to a native `NSWindow` and each `xdg_popup` to a borderless child `NSPanel` anchored to its parent window.
  - Decodes H.264/HEVC Annex-B frames via hardware **VideoToolbox** into `IOSurface`-backed `CVPixelBuffer`s bound zero-copy through `CVMetalTextureCache` into `CAMetalLayer`, and blits lossless LZ4 deltas directly into `MTLTexture` (refusing to allocate blank textures from partial deltas or resurrect closed windows).
  - Translates macOS `NSEvent` keyboard, mouse, scroll, and optional `⌘ → Ctrl` shortcuts into Linux `evdev` scancodes, and synchronizes `NSPasteboard` with Linux Wayland clipboards.
- **Sandboxed Local Folder Provider (`LocalFolderShareProvider`):** Executes incoming FUSE POSIX RPCs using real Darwin file descriptors (`open`, `pread`, `pwrite`, `ftruncate`, `fsync`, `renamex_np`, `utimensat`, `close`), enforcing strict canonical `realpath` containment inside each exported root folder and `EROFS` on read-only shares.
- **Packaging & Entitlements (`macos/scripts/package-app.sh`):** Builds release `MaxgusMirrorApp` and `mxmcli`, generates `AppIcon.icns`, stamps `Info.plist` privacy usage strings (`NSLocalNetworkUsageDescription`, `NSMicrophoneUsageDescription`, `NSCameraUsageDescription`, `NSDesktopFolderUsageDescription`, `NSDocumentsFolderUsageDescription`, `NSDownloadsFolderUsageDescription`), and signs with Hardened Runtime entitlements (`com.apple.security.device.camera`, `com.apple.security.device.audio-input`).

---

## 7. Packaging, CI & Release Pipelines

- **Linux Installer (`install-linux.sh`):** Single-command installer supporting prebuilt GitHub Release tarballs (with SHA-256 verification) or `--from-source` Cargo builds, configuring `systemd --user`, `loginctl enable-linger`, tray autostart, and optional `firewalld`/`ufw` `9443/udp` rules.
- **GitHub Actions CI (`.github/workflows/ci.yml`):** Runs `cargo clippy --workspace --all-targets -- -D warnings` + `cargo test --workspace` on `ubuntu-latest` and `swift test` + `swift build -c release` on `macos-15`.
- **GitHub Actions Release (`.github/workflows/release.yml`):** Triggered by `v*` tags to build and attach `maxgus-mirror-linux-x86_64.tar.gz`, `Maxgus-mirror-macos-arm64.dmg`, `Maxgus-mirror-macos-arm64.zip`, `mxmcli-macos-arm64.tar.gz`, and `.sha256` checksums.
