<div align="center">

# Maxgus-mirror

**Stream native Linux Wayland applications seamlessly onto macOS — rootless windows, hardware-accelerated video, dedicated low-latency input, bidirectional MacBook audio, virtual MacBook camera, shared local folders (FUSE3), and zero-trust mTLS over QUIC.**

[![CI](https://github.com/alejandro-llanes/maxgus-mirror/actions/workflows/ci.yml/badge.svg)](https://github.com/alejandro-llanes/maxgus-mirror/actions/workflows/ci.yml)
[![Release](https://github.com/alejandro-llanes/maxgus-mirror/actions/workflows/release.yml/badge.svg)](https://github.com/alejandro-llanes/maxgus-mirror/releases)
![Linux Rust](https://img.shields.io/badge/Linux_Daemon_%26_Tray-Rust-orange?logo=rust)
![macOS Swift 6](https://img.shields.io/badge/macOS_Client-Swift_6_%2F_SwiftUI_%2F_Metal-blue?logo=apple)
![Transport](https://img.shields.io/badge/Transport-QUIC_%2B_TLS_1.3_%2B_mTLS-00b894)
![Wayland](https://img.shields.io/badge/Display-Native_Wayland-f39c12)

<br />

<img src="docs/screenshots/macos-launcher.png" alt="Maxgus-mirror macOS Multi-Server Workspace with Video, Audio, Camera, and Shared Folders Inspector" width="100%" />

*Native macOS multi-server launcher connected to a Fedora KDE Wayland host — live RTT & codec telemetry, category filters, Retina Linux app icons, and dedicated UDP controls for Audio, Camera, and Shared Local Folders.*

</div>

---

## Feature Showcase (macOS & Linux)

### Zero-Trust One-Click Pairing (macOS ↔ Linux)

<table>
  <tr>
    <td width="54%" align="center">
      <img src="docs/screenshots/macos-pairing.png" alt="macOS Pairing Modal with Request Approval on Linux Tray" width="100%" />
      <br /><sub><b>macOS Client:</b> Request one-click approval on the Linux tray or paste a single-use token</sub>
    </td>
    <td width="46%" align="center">
      <img src="docs/screenshots/linux-pairing-prompt.png" alt="Linux Incoming mTLS Pairing Approval Dialog" width="100%" />
      <br /><sub><b>Linux Host:</b> Verify the client's CSR SHA-256 fingerprint and click <b>Accept Pairing</b></sub>
    </td>
  </tr>
</table>

### Local Folder Sharing (macOS → Linux FUSE3)

<table>
  <tr>
    <td width="52%" align="center">
      <img src="docs/screenshots/macos-shared-folders.png" alt="macOS Shared Folders Inspector with R/W and R/O controls and Linux FUSE3 mount path" width="100%" />
      <br /><sub><b>macOS Shared Folders Inspector:</b> Pick any local macOS folders with per-folder <b>R/W</b> or <b>R/O</b> controls — mounted automatically on Linux at <code>~/MacShared</code></sub>
    </td>
    <td width="48%" valign="top">
      <br />
      <ul>
        <li><b>Save directly to your Mac from Linux apps</b> — open a spreadsheet in <b>LibreOffice Calc</b>, browse in <b>Dolphin</b>, or edit code in <b>Emacs / VS Code</b> and save straight into <code>~/MacShared/&lt;FolderName&gt;</code>.</li>
        <li><b>Zero SSH / SMB setup &amp; zero root privileges</b> — mounts via unprivileged FUSE3 (<code>fusermount3</code>) over a dedicated mTLS QUIC/UDP connection (<code>maxgus-mirror-fs/1</code>).</li>
        <li><b>Full POSIX semantics</b> — supports atomic save temp files + <code>rename</code> overwrite, <code>O_EXCL</code> lockfiles, random-offset <code>pread</code>/<code>pwrite</code>, <code>fsync</code>, and live macOS disk space (<code>statfs</code>).</li>
        <li><b>Sandboxed by design</b> — enforces canonical <code>realpath</code> containment on macOS (blocking <code>..</code> traversal and symlink escapes) and automatically unmounts on disconnect.</li>
      </ul>
    </td>
  </tr>
</table>

### Linux System Tray & Application Export Control

<table>
  <tr>
    <td width="35%" align="center">
      <img src="docs/screenshots/linux-tray-menu.png" alt="Linux System Tray Menu" width="100%" />
      <br /><sub><b>Linux System Tray (<code>maxgus-mirror-tray</code>):</b> Live status, Accept/Deny pairing, Pause/Resume, Restart, Quit, and category toggles</sub>
    </td>
    <td width="65%" align="center">
      <img src="docs/screenshots/linux-app-selector.png" alt="Linux Exported Applications and Categories Qt6 Selector" width="100%" />
      <br /><sub><b>Export Policy Picker (Qt6):</b> Searchable checklist to control exactly which categories and individual Linux apps are exported to macOS</sub>
    </td>
  </tr>
</table>

---

## Why Maxgus-mirror?

Traditional remote desktop tools mirror an entire virtual screen inside a single blurry window. **Maxgus-mirror** turns any Linux machine (workstation, VM, or headless server) into a seamless **application server** for your Mac:

- **Rootless Native macOS Windows** — Each Linux Wayland `xdg_toplevel` becomes a real macOS `NSWindow` with Mission Control, Stage Manager, Cmd-Tab, HiDPI scaling (`wp_viewporter`), popups (`NSPanel`), and native cursors (`wp_cursor_shape_v1`).
- **5-Connection QUIC/UDP Architecture** — Bulk video frames or large file saves *never* stall your mouse, keyboard, audio, or webcam:
  - `maxgus-mirror/1` — Control Plane (Stream 0) + multiplexed Wayland Video/LZ4 frames (Streams 1..N) with **BBR** congestion control.
  - `maxgus-mirror-input/1` — Dedicated mTLS QUIC/UDP socket exclusively for mouse/keyboard/scroll with pointer-motion coalescing.
  - `maxgus-mirror-audio/1` — Optional dedicated mTLS QUIC/UDP audio bridge linking your **MacBook speakers & microphone** directly into Linux PipeWire (`Maxgus-mirror Mac Speakers` & `Maxgus-mirror Mac Microphone`).
  - `maxgus-mirror-camera/1` — Optional dedicated mTLS QUIC/UDP webcam bridge streaming your **MacBook / Continuity iPhone / USB camera** into a Linux PipeWire virtual camera (`Video/Source`, default) and/or `v4l2loopback` (`/dev/video*`).
  - `maxgus-mirror-fs/1` — Optional dedicated mTLS QUIC/UDP **Shared Folders** bridge mounting selected macOS local folders at `~/MacShared/<FolderName>` on Linux via unprivileged FUSE3 (`fusermount3`) with per-folder **Read & Write / Read-Only** controls and strict canonical path sandboxing — so Linux apps like LibreOffice Calc, Dolphin, or VS Code can open and save files directly to your Mac.
- **Dual Rendering Pipelines** — Switch per-server between **Auto / Lossless LZ4** (razor-sharp text in Metal) and hardware-decoded **H.264** or **H.265/HEVC** (NVENC / VA-API / `libx264` / `libx265` → Apple `VideoToolbox` zero-copy `IOSurface` → Metal).
- **Multi-Server macOS Workspace** — Connect to multiple Linux machines simultaneously from one sleek SwiftUI sidebar with live RTT telemetry, category filters, grid/list launcher, and per-server audio/codec settings.
- **Linux System Tray (`maxgus-mirror-tray`)** — Control your host right from the KDE/GNOME/Wayland panel:
  - **Pause / Resume**, **Restart**, or **Quit** the background service
  - **One-click Accept / Deny** incoming macOS pairing requests with native desktop notifications
  - **Export Policy Picker** to choose exactly which **categories** and **individual applications** are visible & launchable from macOS
- **Zero-Trust mTLS Security** — Every host generates its own local PKI CA; Macs pair via one-click Linux tray approval or a single-use token over TLS 1.3 (`maxgus-mirror-pair/1`) and authenticate every QUIC connection with mutual TLS client certificates.

---

## Architecture Overview

```mermaid
flowchart LR
    subgraph macOS["macOS Client (Swift 6 · SwiftUI · Metal · VideoToolbox · CoreAudio · AVFoundation)"]
        UI["Maxgus-mirror.app\nMulti-Server Launcher & Windows"]
        COMP["Metal + VideoToolbox\nZero-Copy Compositor"]
        AUDIO_MAC["CoreAudio Bridge\nSpeaker & Mic Picker"]
        CAM_MAC["AVFoundation Camera\nFaceTime / Continuity / USB"]
        FS_MAC["Sandboxed Folder Provider\nNSOpenPanel · R/W & R/O Shares"]
    end

    subgraph QUIC["5 Independent mTLS QUIC/UDP Connections (Port 9443/udp · BBR)"]
        C1["maxgus-mirror/1\nControl Plane + H.264/HEVC/LZ4 Frames"]
        C2["maxgus-mirror-input/1\nDedicated Low-Latency Input + Coalescing"]
        C3["maxgus-mirror-audio/1\nDedicated Bidirectional 48kHz PCM Audio"]
        C4["maxgus-mirror-camera/1\nDedicated Low-Latency MJPEG Camera"]
        C5["maxgus-mirror-fs/1\nDedicated Shared Folders CBOR RPC"]
    end

    subgraph Linux["Linux Host (Rust · systemd --user · Wayland · PipeWire · FUSE3)"]
        DAEMON["maxgus-mirror-daemon\nHeadless Wayland Compositor & Policy Filter"]
        APPS["Isolated Linux Apps\nLibreOffice · Firefox · Edge · Dolphin"]
        PW["PipeWire Virtual Audio\nmaxgus_mirror_out · maxgus_mirror_mic"]
        PWCAM["Virtual Webcam\nPipeWire Video/Source + v4l2loopback"]
        FUSE["FUSE3 Virtual Mount\n~/MacShared/<FolderName>"]
        TRAY["maxgus-mirror-tray\nPause/Restart/Quit · Pairing · App Selector"]
    end

    UI <--> C1 <--> DAEMON
    COMP <--> C2 <--> DAEMON
    AUDIO_MAC <--> C3 <--> PW
    CAM_MAC --> C4 --> PWCAM
    FS_MAC <--> C5 <--> FUSE
    DAEMON <--> APPS
    APPS <--> FUSE
    DAEMON <--> PW
    TRAY <-->|"Unix Admin IPC\nmaxgus-mirror-admin.sock"| DAEMON
```

See [maxgus_mirror_architecture.md](./maxgus_mirror_architecture.md) for the deep-dive technical specification.

---

## Installation

### 1. Linux Host (Daemon + System Tray)

#### Option A — One-Command Easy Install (Recommended)

Run the automated Linux installer directly from GitHub (downloads the latest prebuilt release, verifies SHA-256, sets up `systemd --user` + linger, and enables the system tray autostart):

```bash
curl -fsSL https://raw.githubusercontent.com/alejandro-llanes/maxgus-mirror/main/install-linux.sh | bash
```

Pass flags after `bash -s --` to customize installation (e.g. open the firewall automatically):

```bash
curl -fsSL https://raw.githubusercontent.com/alejandro-llanes/maxgus-mirror/main/install-linux.sh | bash -s -- --open-firewall
```

#### Option B — Install from a GitHub Release Tarball

1. Download `maxgus-mirror-linux-x86_64.tar.gz` from the [Releases](https://github.com/alejandro-llanes/maxgus-mirror/releases) page.
2. Extract and run the bundled installer:
   ```bash
   mkdir -p maxgus-mirror && tar -xzf maxgus-mirror-linux-x86_64.tar.gz -C maxgus-mirror
   cd maxgus-mirror
   ./install-linux.sh --open-firewall
   ```

#### Option C — Build & Install from Source (Requires Rust 1.85+)

```bash
git clone https://github.com/alejandro-llanes/maxgus-mirror.git
cd maxgus-mirror
./install-linux.sh --from-source --open-firewall
```

<details>
<summary><strong>Installer Flags, Runtime Dependencies & Firewall Setup</strong></summary>

**`install-linux.sh` options:**
| Flag | Description |
| :--- | :--- |
| `--from-source` | Compile `maxgus-mirror-daemon` and `maxgus-mirror-tray` from local source via Cargo |
| `--version <tag>` | Install a specific release tag (e.g. `--version v1.0.0`) |
| `--port <port>` | Set QUIC UDP listen port in `~/.config/maxgus-mirror/daemon.env` (default: `9443`) |
| `--san <hostname>` | Add an extra TLS SAN hostname or IP to the host certificate |
| `--open-firewall` | Automatically allow `9443/udp` in `firewalld` or `ufw` (uses `sudo`) |
| `--no-tray` | Skip auto-launching `maxgus-mirror-tray` (useful on headless servers) |
| `--uninstall` | Stop the service and remove installed binaries, systemd unit, and autostart entry |

**Recommended runtime packages on Linux:**
- **Fedora / RHEL:**
  ```bash
  sudo dnf install ffmpeg xkbcomp pipewire-utils fuse3 gstreamer1-plugins-good gstreamer1-plugin-pipewire libnotify python3-pyside6
  ```
- **Ubuntu / Debian:**
  ```bash
  sudo apt install ffmpeg x11-xkb-utils pulseaudio-utils fuse3 gstreamer1.0-plugins-good gstreamer1.0-pipewire libnotify-bin zenity
  ```
- **Arch Linux:**
  ```bash
  sudo pacman -S ffmpeg xorg-xkbcomp pipewire-pulse fuse3 gst-plugins-good gst-plugin-pipewire libnotify pyside6
  ```

**Manual firewall configuration (QUIC uses UDP `9443`):**
- **firewalld (Fedora/RHEL):**
  ```bash
  sudo firewall-cmd --permanent --add-port=9443/udp && sudo firewall-cmd --reload
  ```
- **UFW (Ubuntu/Debian):**
  ```bash
  sudo ufw allow 9443/udp
  ```

**Enable background persistence after logout (headless / SSH hosts):**
```bash
sudo loginctl enable-linger "$USER"
```

</details>

---

### 2. macOS Client (`Maxgus-mirror.app` + `mxmcli`)

**Requirements:** macOS 15.0 (Sequoia) or newer.

#### Option A — Install from GitHub Releases (`.dmg`)

1. Download **`Maxgus-mirror-macos-arm64.dmg`** from [Releases](https://github.com/alejandro-llanes/maxgus-mirror/releases).
2. Open the `.dmg` and drag **Maxgus-mirror.app** into **Applications**.
3. Release builds are ad-hoc signed; if macOS Gatekeeper warns on first launch, run once:
   ```bash
   xattr -cr /Applications/Maxgus-mirror.app
   ```
4. *(Optional)* Link the bundled CLI into your `PATH`:
   ```bash
   mkdir -p ~/.local/bin
   ln -sf /Applications/Maxgus-mirror.app/Contents/MacOS/mxmcli ~/.local/bin/mxmcli
   ```

#### Option B — Build & Install from Source (Requires Xcode / Swift 6)

```bash
git clone https://github.com/alejandro-llanes/maxgus-mirror.git
cd maxgus-mirror
./macos/scripts/package-app.sh --install
```

This compiles both `MaxgusMirrorApp` and `mxmcli` in `--release` mode, generates `AppIcon.icns`, signs the bundle, installs `/Applications/Maxgus-mirror.app`, and symlinks `~/.local/bin/mxmcli`.

---

## Pairing Your Mac & Linux Host

Maxgus-mirror supports two zero-trust mTLS pairing methods:

### Method 1 — One-Click Linux System Tray Approval (Fastest)
1. Ensure **`maxgus-mirror-tray`** is running in your Linux desktop panel (autostarts automatically on login).
2. On macOS, open **Maxgus-mirror**, click **`+`** to add your Linux host (`hostname` or LAN IP, port `9443`), and click **Pair & Connect**.
3. Click **Request Approval** in the pairing modal.
4. On Linux, a notification and approval prompt appear immediately — click **Accept** (or open the tray menu → **Accept Pairing**).
5. Your Mac automatically receives its signed mTLS client certificate and connects!

### Method 2 — Single-Use Pairing Token (Headless / SSH)
1. Generate a 5-minute single-use token on Linux (either via **Tray → Generate Pairing Token** or terminal):
   ```bash
   ~/.local/bin/maxgus-mirror-daemon pair
   ```
2. Enter the `XXXX-XXXX-XXXX-XXXX` token (and optional SHA-256 fingerprint) in the macOS **Pair with Host** modal, or pair via CLI:
   ```bash
   mxmcli pair <linux-host> <TOKEN> 9443
   ```

---

## Using the Linux System Tray (`maxgus-mirror-tray`)

The tray icon displays a live status dot reflecting the daemon's state:

| Status Dot | Meaning |
| :---: | :--- |
| 🟢 Green | Service running and accepting macOS connections |
| 🟠 Orange | Service paused (new app launches blocked until resumed) |
| 🟡 Gold | Incoming macOS pairing request awaiting Accept / Deny |
| 🔴 Red | Daemon stopped or unreachable |

**Tray Menu Actions:**
- **Accept / Deny Pairing Request** — Approve or reject pending Macs directly from the panel or popup dialog.
- **Pause / Resume Service** — Temporarily block remote app launches without tearing down systemd.
- **Restart Service** — Restarts `maxgus-mirror.service` cleanly via `systemctl --user`.
- **Generate Pairing Token** — Mints a single-use token and displays it with the host's SHA-256 fingerprint.
- **Exported Categories** — Toggle entire XDG categories (`Development`, `Internet`, `Office`, `Graphics`, `Media`, `System`, `Utilities`) on/off live.
- **Select Exported Applications…** — Opens a searchable checklist window (Qt6 `PySide6` with `zenity` fallback) to pick exactly which apps and categories are exported. Changes are persisted to `~/.config/maxgus-mirror/export-policy.json` and enforced immediately by the daemon on both `ListApps` and `LaunchApp`.
- **Quit (Stop Service & Exit)** — Stops `maxgus-mirror.service` and exits the tray.
- **Close Tray Only** — Closes the panel icon while leaving `maxgus-mirror.service` running in the background.

---

## MacBook Audio, Camera & Shared Folders (Dedicated UDP)

### Audio (PipeWire ↔ CoreAudio)
1. Open the right-hand **Inspector** for any connected server in **Maxgus-mirror.app**.
2. Toggle **Speakers (Linux → Mac)** and/or **Microphone (Mac → Linux)** on and pick your preferred Mac devices (MacBook Speakers, AirPods, Studio Display, external USB mic).
3. Maxgus-mirror opens the dedicated `maxgus-mirror-audio/1` QUIC/UDP link and creates two PipeWire virtual devices on Linux:
   - **Sink:** `Maxgus-mirror Mac Speakers` (`maxgus_mirror_out`)
   - **Source:** `Maxgus-mirror Mac Microphone` (`maxgus_mirror_mic`)
4. Newly launched apps automatically inherit `PULSE_SINK=maxgus_mirror_out` and `PULSE_SOURCE=maxgus_mirror_mic`, and you can also pick them inside any Linux app's audio settings (Firefox, Edge, Discord, Zoom, OBS, etc.).

### Camera (AVFoundation → PipeWire / V4L2)
1. In the **Inspector**, toggle **Forward Mac Camera (Mac → Linux)** on and pick your Mac camera (FaceTime HD, Continuity iPhone Camera, USB webcam), quality (`480p` / `720p` / `1080p` @ 30 fps), and Linux backend.
2. Maxgus-mirror opens a dedicated `maxgus-mirror-camera/1` QUIC/UDP connection (your Mac camera LED only stays active while enabled) and supports both Linux virtual camera backends:
   - **PipeWire (Default — zero setup, no root/kernel module):** Publishes `Maxgus-mirror-MacBook-Camera` directly into PipeWire's `Video → Sources` graph (`pipewiresink`). Works out of the box in Firefox, OBS, and Chromium/Edge (launched with `--enable-features=PipeWireCamera`).
   - **V4L2 Loopback (`/dev/video*`) or Both:** For legacy apps that only open `/dev/video*` directly, load `v4l2loopback` once on Linux and choose **V4L2 Loopback** or **Both**:
     ```bash
     # Fedora (RPM Fusion) / Ubuntu / Arch: install v4l2loopback, then load:
     sudo modprobe v4l2loopback video_nr=10 card_label="Maxgus-mirror MacBook Camera" exclusive_caps=1
     ```

### Shared Local Folders (macOS → Linux FUSE3)
1. In the **Inspector**, open **Shared Folders (Dedicated UDP)** and click **Add Local Folder…** to select one or more macOS directories (e.g. `~/Documents`, `~/Downloads`, or a project folder).
2. Choose **R/W** (Read & Write) or **R/O** (Read-Only) per folder.
3. Maxgus-mirror opens the dedicated `maxgus-mirror-fs/1` mTLS QUIC/UDP connection and mounts your folders at **`~/MacShared/<FolderName>`** on Linux via unprivileged FUSE3 (`fusermount3`).
4. In **LibreOffice Calc**, **Dolphin**, **Firefox**, or any Linux terminal, open and save files directly inside `~/MacShared/<FolderName>` — changes appear immediately on your Mac, and the mount unmounts cleanly when you disable sharing or disconnect.

---

## CLI Reference (`mxmcli` & `maxgus-mirror-daemon`)

### macOS (`mxmcli`)
```bash
# Request interactive tray approval from Linux
mxmcli pair fedora.local APPROVE 9443

# Pair with a single-use token
mxmcli pair fedora.local ABCD-EFGH-JKLM-NPQR 9443

# Probe connectivity, RTT, capabilities & exported apps
mxmcli probe fedora.local 9443

# Launch a remote app (LZ4 lossless, H.264, or H.265/HEVC)
mxmcli launch fedora.local Alacritty 9443
mxmcli launch fedora.local org.mozilla.firefox 9443 --video
mxmcli launch fedora.local org.mozilla.firefox 9443 --hevc

# Share a local macOS folder onto Linux ~/MacShared via dedicated QUIC + FUSE3
mxmcli share fedora.local ~/Documents
mxmcli share fedora.local ~/Work/Reference --ro
```

### Linux (`maxgus-mirror-daemon`)
```bash
# Service management
systemctl --user status maxgus-mirror.service
systemctl --user restart maxgus-mirror.service
journalctl --user -u maxgus-mirror.service -f

# Mint a 5-minute pairing token
~/.local/bin/maxgus-mirror-daemon pair

# List discovered .desktop applications on this Linux host
~/.local/bin/maxgus-mirror-daemon list-apps

# Launch tray manually
~/.local/bin/maxgus-mirror-tray
```

---

## Automated Releases (GitHub Actions)

This repository includes two GitHub Actions workflows:

- **CI (`.github/workflows/ci.yml`)** — Runs on every push and pull request to `main`:
  - **Linux (`ubuntu-latest`):** `cargo clippy --workspace --all-targets -- -D warnings` and `cargo test --workspace` (including H.264/HEVC codec & export policy tests).
  - **macOS (`macos-15`):** `swift test` and `swift build -c release`.
- **Release (`.github/workflows/release.yml`)** — Triggers automatically on any pushed `v*` tag (or via **Actions → Release → Run workflow**):
  - Builds & attaches **`maxgus-mirror-linux-x86_64.tar.gz`** (+ `.sha256`) containing `maxgus-mirror-daemon`, `maxgus-mirror-tray`, systemd/autostart units, and `install-linux.sh`.
  - Builds & attaches **`Maxgus-mirror-macos-arm64.dmg`**, **`Maxgus-mirror-macos-arm64.zip`**, and **`mxmcli-macos-arm64.tar.gz`** (+ `.sha256` checksums).

To publish a new release:
```bash
git tag -a v1.0.0 -m "Release v1.0.0"
git push origin v1.0.0
```

---

## Repository Structure

```text
maxgus-mirror/
├── install-linux.sh                  # One-command Linux installer (release tarball or --from-source)
├── maxgus_mirror_architecture.md     # Full system architecture specification
├── .github/workflows/
│   ├── ci.yml                        # Linux (Rust) + macOS (Swift) CI pipeline
│   └── release.yml                   # Cross-platform GitHub Release builder (.tar.gz + .dmg + .zip)
├── protocol/
│   ├── control-plane.cddl            # Control Plane & pairing CBOR schema (Stream 0)
│   └── data-plane.cddl               # Wayland frames, H.264/HEVC & evdev input schema (Streams 1..N)
├── linux/                            # Rust workspace (Linux host)
│   ├── scripts/install-daemon.sh     # Source build + systemd + tray installer
│   ├── systemd/
│   │   ├── maxgus-mirror.service     # systemd --user service unit
│   │   └── maxgus-mirror-tray.desktop# XDG autostart & application launcher entry
│   └── crates/
│       ├── maxgus-protocol/          # Length-prefixed CBOR Control, Data & Shared Folder (FS) codecs
│       ├── maxgus-discovery/         # XDG .desktop scanner, icon cache & ExportPolicy filter
│       ├── maxgus-transport/         # 5-connection QUIC/mTLS server, FUSE3 folder mount & Admin IPC
│       ├── maxgus-wayland/           # Headless Wayland compositor, LZ4/H.264/HEVC, PipeWire audio & camera
│       ├── maxgus-daemon/            # Daemon CLI (serve, pair, list-apps)
│       └── maxgus-tray/              # System tray UI (StatusNotifierItem via pure-Rust ksni/zbus)
└── macos/                            # SwiftPM package (macOS 15+, Swift 6)
    ├── scripts/package-app.sh        # Release .app bundle builder, icon generator & /Applications installer
    ├── Sources/
    │   ├── MaxgusProtocol/           # CBOR Control, Data & Shared Folder (FS) codecs
    │   ├── MaxgusTransport/          # Network.framework QUIC/mTLS, PKCS#10 CSR, sandboxed folder provider
    │   ├── MaxgusCompositor/         # Metal + VideoToolbox renderer, NSWindow/NSPanel, Audio/Camera, evdev
    │   ├── MaxgusMirrorApp/          # Multi-server SwiftUI + AppKit launcher UI
    │   └── mxmcli/                   # Command-line client (pair, probe, launch, share)
    └── Tests/MaxgusProtocolTests/    # Cross-language wire, CSR, LZ4, framing & folder sandboxing tests
```

---

## Troubleshooting

| Issue | Fix |
| :--- | :--- |
| **Mac cannot connect / QUIC timeout** | Ensure UDP port `9443` is allowed on Linux (`firewall-cmd --add-port=9443/udp` or `ufw allow 9443/udp`) and `systemctl --user status maxgus-mirror` is `active (running)`. |
| **"No Linux tray app is running" when pairing** | Start `~/.local/bin/maxgus-mirror-tray` on Linux, or use a one-time token via `~/.local/bin/maxgus-mirror-daemon pair`. |
| **Tray icon not visible on GNOME** | Install the GNOME Shell **AppIndicator and KStatusNotifierItem Support** extension (KDE Plasma and Waybar support StatusNotifierItem natively). |
| **Gatekeeper blocks `Maxgus-mirror.app` on macOS** | Run `xattr -cr /Applications/Maxgus-mirror.app` once after downloading from GitHub Releases. |
| **Apps report "Service paused"** | Click the Linux system tray icon → **Resume Service** (or check `~/.config/maxgus-mirror/export-policy.json`). |
| **No audio on MacBook** | Verify `pactl` / `pipewire-pulse` is installed on Linux and toggle **Speakers / Microphone** on in the macOS Inspector. |
| **Shared folder fails to mount on Linux** | Verify `fuse3` (`fusermount3`) is installed and `/dev/fuse` is accessible; ensure `NoNewPrivileges` is not set in `~/.config/systemd/user/maxgus-mirror.service`. |
