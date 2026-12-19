#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Maxgus-mirror Linux Installer
#
# Installs:
#   - maxgus-mirror-daemon  (~/.local/bin/maxgus-mirror-daemon)
#   - maxgus-mirror-tray    (~/.local/bin/maxgus-mirror-tray)
#   - systemd --user unit   (~/.config/systemd/user/maxgus-mirror.service)
#   - XDG tray autostart    (~/.config/autostart/maxgus-mirror-tray.desktop)
#   - Desktop menu entry    (~/.local/share/applications/maxgus-mirror-tray.desktop)
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/alejandro-llanes/maxgus-mirror/main/install-linux.sh | bash
#   ./install-linux.sh [--from-source] [--version vX.Y.Z] [--port 9443] [--san myhost]
#                      [--no-tray] [--open-firewall] [--uninstall]
# ==============================================================================

REPO="${MAXGUS_REPO:-alejandro-llanes/maxgus-mirror}"
VERSION="${MAXGUS_VERSION:-latest}"
PORT="${MAXGUS_PORT:-9443}"
EXTRA_SAN="${MAXGUS_SAN:-}"
FROM_SOURCE=false
START_TRAY=true
OPEN_FIREWALL=false
UNINSTALL=false

BIN_DIR="${HOME}/.local/bin"
UNIT_DIR="${HOME}/.config/systemd/user"
CONF_DIR="${HOME}/.config/maxgus-mirror"
AUTOSTART_DIR="${HOME}/.config/autostart"
APPS_DIR="${HOME}/.local/share/applications"

BOLD='\033[1m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
RESET='\033[0m'

info()  { printf "${CYAN}==>${RESET} ${BOLD}%s${RESET}\n" "$*"; }
ok()    { printf "${GREEN}  ✓${RESET} %s\n" "$*"; }
warn()  { printf "${YELLOW}  !${RESET} %s\n" "$*"; }
error() { printf "${RED}error:${RESET} %s\n" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Maxgus-mirror Linux Installer

Usage:
  $(basename "$0") [options]

Options:
  --from-source       Build from local source tree with Cargo (auto-enabled inside git clone)
  --version <tag>     Install a specific GitHub Release tag (e.g. v0.2.0; default: latest)
  --repo <owner/repo> Override GitHub repository (default: ${REPO})
  --port <port>       QUIC UDP listen port written to daemon.env (default: 9443)
  --san <hostname>    Extra TLS SAN hostname/IP for the host certificate
  --no-tray           Do not auto-launch maxgus-mirror-tray after install
  --open-firewall     Open UDP port in firewalld or ufw (uses sudo)
  --uninstall         Stop and remove Maxgus-mirror binaries, systemd unit, and autostart
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-source)   FROM_SOURCE=true; shift ;;
    --version)       VERSION="$2"; shift 2 ;;
    --version=*)     VERSION="${1#*=}"; shift ;;
    --repo)          REPO="$2"; shift 2 ;;
    --repo=*)        REPO="${1#*=}"; shift ;;
    --port)          PORT="$2"; shift 2 ;;
    --port=*)        PORT="${1#*=}"; shift ;;
    --san)           EXTRA_SAN="$2"; shift 2 ;;
    --san=*)         EXTRA_SAN="${1#*=}"; shift ;;
    --no-tray)       START_TRAY=false; shift ;;
    --open-firewall) OPEN_FIREWALL=true; shift ;;
    --uninstall)     UNINSTALL=true; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               error "Unknown option: $1 (try --help)" ;;
  esac
done

if [[ "$(uname -s)" != "Linux" ]]; then
  error "This installer is for Linux hosts. On macOS, run ./macos/scripts/package-app.sh --install or open Maxgus-mirror.dmg."
fi

do_uninstall() {
  info "Uninstalling Maxgus-mirror..."
  systemctl --user disable --now maxgus-mirror.service 2>/dev/null || true
  pkill -f '/maxgus-mirror-tray' 2>/dev/null || true
  rm -f "${BIN_DIR}/maxgus-mirror-daemon" \
        "${BIN_DIR}/maxgus-mirror-tray" \
        "${UNIT_DIR}/maxgus-mirror.service" \
        "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop" \
        "${APPS_DIR}/maxgus-mirror-tray.desktop"
  systemctl --user daemon-reload 2>/dev/null || true
  ok "Removed binaries, systemd service, and tray autostart."
  warn "Config & mTLS keys preserved in ${CONF_DIR} (delete manually if desired)."
  exit 0
}

if [[ "${UNINSTALL}" == "true" ]]; then
  do_uninstall
fi

ARCH="$(uname -m)"
case "${ARCH}" in
  x86_64|amd64) ARCH_SLUG="x86_64" ;;
  aarch64|arm64) ARCH_SLUG="aarch64" ;;
  *) error "Unsupported CPU architecture: ${ARCH}" ;;
esac

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

DAEMON_BIN=""
TRAY_BIN=""
SERVICE_FILE=""
DESKTOP_FILE=""

install_from_source() {
  local linux_dir="$1"
  export PATH="${HOME}/.cargo/bin:${PATH}"
  if ! command -v cargo >/dev/null 2>&1; then
    error "Rust/Cargo is required for --from-source. Install via https://rustup.rs and re-run."
  fi
  info "Building maxgus-mirror-daemon & maxgus-mirror-tray from source (release)..."
  cargo build --release --manifest-path "${linux_dir}/Cargo.toml" -p maxgus-daemon -p maxgus-tray
  DAEMON_BIN="${linux_dir}/target/release/maxgus-mirror-daemon"
  TRAY_BIN="${linux_dir}/target/release/maxgus-mirror-tray"
  SERVICE_FILE="${linux_dir}/systemd/maxgus-mirror.service"
  DESKTOP_FILE="${linux_dir}/systemd/maxgus-mirror-tray.desktop"
}

download_release_tarball() {
  local asset="maxgus-mirror-linux-${ARCH_SLUG}.tar.gz"
  local base_url
  if [[ "${VERSION}" == "latest" ]]; then
    base_url="https://github.com/${REPO}/releases/latest/download"
  else
    base_url="https://github.com/${REPO}/releases/download/${VERSION}"
  fi

  local tar_path="${WORK_DIR}/${asset}"
  local sha_path="${WORK_DIR}/${asset}.sha256"

  info "Downloading ${asset} from GitHub Releases (${REPO} @ ${VERSION})..."
  if command -v curl >/dev/null 2>&1; then
    curl -fL --progress-bar "${base_url}/${asset}" -o "${tar_path}" \
      || error "Failed to download ${base_url}/${asset}. If this is a private repo or no release exists yet, clone the repo and run ./install-linux.sh --from-source"
    curl -fsSL "${base_url}/${asset}.sha256" -o "${sha_path}" 2>/dev/null || true
  elif command -v wget >/dev/null 2>&1; then
    wget -q --show-progress -O "${tar_path}" "${base_url}/${asset}" \
      || error "Failed to download ${base_url}/${asset}."
    wget -q -O "${sha_path}" "${base_url}/${asset}.sha256" 2>/dev/null || true
  else
    error "Neither curl nor wget is installed."
  fi

  if [[ -s "${sha_path}" ]] && command -v sha256sum >/dev/null 2>&1; then
    info "Verifying SHA-256 checksum..."
    (cd "${WORK_DIR}" && sha256sum -c "$(basename "${sha_path}")")
    ok "Checksum verified"
  fi

  mkdir -p "${WORK_DIR}/pkg"
  tar -xzf "${tar_path}" -C "${WORK_DIR}/pkg"
  DAEMON_BIN="${WORK_DIR}/pkg/bin/maxgus-mirror-daemon"
  TRAY_BIN="${WORK_DIR}/pkg/bin/maxgus-mirror-tray"
  SERVICE_FILE="${WORK_DIR}/pkg/systemd/maxgus-mirror.service"
  DESKTOP_FILE="${WORK_DIR}/pkg/systemd/maxgus-mirror-tray.desktop"
}

# Resolve installation source:
# 1. Extracted release tarball next to this script
# 2. Local git clone (--from-source or linux/Cargo.toml present)
# 3. Prebuilt GitHub Release tarball
if [[ "${FROM_SOURCE}" == "false" && -n "${SCRIPT_DIR}" && -x "${SCRIPT_DIR}/bin/maxgus-mirror-daemon" ]]; then
  info "Detected prebuilt release bundle in ${SCRIPT_DIR}"
  DAEMON_BIN="${SCRIPT_DIR}/bin/maxgus-mirror-daemon"
  TRAY_BIN="${SCRIPT_DIR}/bin/maxgus-mirror-tray"
  SERVICE_FILE="${SCRIPT_DIR}/systemd/maxgus-mirror.service"
  DESKTOP_FILE="${SCRIPT_DIR}/systemd/maxgus-mirror-tray.desktop"
elif [[ "${FROM_SOURCE}" == "true" ]]; then
  if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/linux/Cargo.toml" ]]; then
    install_from_source "${SCRIPT_DIR}/linux"
  elif [[ -f "./linux/Cargo.toml" ]]; then
    install_from_source "$(pwd)/linux"
  else
    error "--from-source requires running inside the maxgus-mirror repository."
  fi
elif [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/linux/Cargo.toml" ]]; then
  install_from_source "${SCRIPT_DIR}/linux"
else
  download_release_tarball
fi

[[ -f "${DAEMON_BIN}" ]] || error "Missing daemon binary: ${DAEMON_BIN}"
[[ -f "${TRAY_BIN}" ]]   || error "Missing tray binary: ${TRAY_BIN}"

info "Installing binaries to ${BIN_DIR}..."
mkdir -p "${BIN_DIR}" "${UNIT_DIR}" "${CONF_DIR}" "${AUTOSTART_DIR}" "${APPS_DIR}"
chmod 700 "${CONF_DIR}"

# Stop running service/tray before swapping binaries to prevent ETXTBSY
systemctl --user stop maxgus-mirror.service 2>/dev/null || true
pkill -f '/maxgus-mirror-tray' 2>/dev/null || true
sleep 0.2

install -m 0755 "${DAEMON_BIN}" "${BIN_DIR}/maxgus-mirror-daemon"
install -m 0755 "${TRAY_BIN}" "${BIN_DIR}/maxgus-mirror-tray"
ok "Installed maxgus-mirror-daemon & maxgus-mirror-tray"

info "Configuring systemd --user service..."
if [[ -f "${SERVICE_FILE}" ]]; then
  install -m 0644 "${SERVICE_FILE}" "${UNIT_DIR}/maxgus-mirror.service"
else
  cat > "${UNIT_DIR}/maxgus-mirror.service" <<'EOF'
[Unit]
Description=Maxgus-mirror Remote Wayland Daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=RUST_LOG=info
Environment=MAXGUS_LISTEN=0.0.0.0:9443
Environment=MAXGUS_SAN=localhost
EnvironmentFile=-%h/.config/maxgus-mirror/daemon.env
ExecStart=%h/.local/bin/maxgus-mirror-daemon serve --listen ${MAXGUS_LISTEN} --san ${MAXGUS_SAN}
Restart=on-failure
RestartSec=3
# Note: NoNewPrivileges is intentionally omitted so unprivileged FUSE3 shared-folder
# mounts can invoke setuid fusermount3.

[Install]
WantedBy=default.target
EOF
fi

HOST_SAN="${EXTRA_SAN:-$(hostname -s 2>/dev/null || echo localhost)}"
if [[ ! -f "${CONF_DIR}/daemon.env" ]]; then
  cat > "${CONF_DIR}/daemon.env" <<EOF
# Maxgus-mirror daemon overrides
RUST_LOG=info
MAXGUS_LISTEN=0.0.0.0:${PORT}
MAXGUS_SAN=${HOST_SAN}
EOF
  chmod 0600 "${CONF_DIR}/daemon.env"
  ok "Created ${CONF_DIR}/daemon.env (UDP port ${PORT}, SAN ${HOST_SAN})"
else
  ok "Preserved existing ${CONF_DIR}/daemon.env"
fi

info "Installing system tray autostart & desktop entry..."
if [[ -f "${DESKTOP_FILE}" ]]; then
  sed "s|%h|${HOME}|g" "${DESKTOP_FILE}" > "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop"
else
  cat > "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Maxgus-mirror Tray
Comment=System tray controller for Maxgus-mirror remote Wayland service
Exec=${HOME}/.local/bin/maxgus-mirror-tray
Icon=preferences-desktop-remote-desktop
Terminal=false
Categories=System;Network;
X-GNOME-Autostart-enabled=true
StartupNotify=false
EOF
fi
cp "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop" "${APPS_DIR}/maxgus-mirror-tray.desktop"
chmod 0644 "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop" "${APPS_DIR}/maxgus-mirror-tray.desktop"
ok "Installed tray autostart entry"

info "Enabling and starting maxgus-mirror.service..."
systemctl --user daemon-reload
systemctl --user enable --now maxgus-mirror.service
ok "maxgus-mirror.service is active"

LINGER="$(loginctl show-user "${USER}" -p Linger --value 2>/dev/null || echo unknown)"
if [[ "${LINGER}" != "yes" ]]; then
  if loginctl enable-linger "${USER}" 2>/dev/null; then
    ok "Enabled systemd user lingering for ${USER}"
  else
    warn "Run once so the daemon stays alive after logout: sudo loginctl enable-linger ${USER}"
  fi
else
  ok "Systemd user lingering already enabled"
fi

if [[ "${START_TRAY}" == "true" ]]; then
  SESSION_GUI_ENV="$(systemctl --user show-environment 2>/dev/null | grep -E '^(WAYLAND_DISPLAY|DISPLAY|XDG_SESSION_TYPE|XDG_CURRENT_DESKTOP|XAUTHORITY|DBUS_SESSION_BUS_ADDRESS)=' || true)"
  if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}${SESSION_GUI_ENV}" ]]; then
    if command -v systemd-run >/dev/null 2>&1; then
      systemd-run --user --quiet --collect --unit="maxgus-mirror-tray-$$" "${BIN_DIR}/maxgus-mirror-tray" 2>/dev/null \
        || { nohup "${BIN_DIR}/maxgus-mirror-tray" >/dev/null 2>&1 & disown 2>/dev/null || true; }
    else
      nohup "${BIN_DIR}/maxgus-mirror-tray" >/dev/null 2>&1 &
      disown 2>/dev/null || true
    fi
    ok "Started maxgus-mirror-tray in your desktop session"
  fi
fi

# Check optional runtime tools
info "Checking recommended runtime tools..."
MISSING=()
command -v ffmpeg   >/dev/null 2>&1 || MISSING+=("ffmpeg (H.264/HEVC video streaming)")
command -v xkbcomp  >/dev/null 2>&1 || MISSING+=("xkbcomp (Wayland keyboard layouts)")
command -v pactl    >/dev/null 2>&1 || MISSING+=("pipewire-utils / pulseaudio-utils (MacBook audio bridge)")
command -v gst-launch-1.0 >/dev/null 2>&1 || MISSING+=("gstreamer1-plugins-good + pipewire-gstreamer (MacBook virtual camera)")
command -v notify-send >/dev/null 2>&1 || MISSING+=("libnotify (desktop pairing notifications)")
if ! python3 -c "import PySide6" >/dev/null 2>&1 && ! command -v zenity >/dev/null 2>&1 && ! command -v kdialog >/dev/null 2>&1; then
  MISSING+=("python3-pyside6 or zenity/kdialog (app selector & pairing popups)")
fi

if [[ ${#MISSING[@]} -eq 0 ]]; then
  ok "All recommended runtime tools are present!"
else
  for item in "${MISSING[@]}"; do
    warn "Optional tool missing: ${item}"
  done
  if command -v dnf >/dev/null 2>&1; then
    echo "    Fedora tip: sudo dnf install ffmpeg xkbcomp pipewire-utils pipewire-gstreamer gstreamer1-plugins-good libnotify python3-pyside6"
  elif command -v apt-get >/dev/null 2>&1; then
    echo "    Ubuntu/Debian tip: sudo apt install ffmpeg x11-xkb-utils pulseaudio-utils gstreamer1.0-tools gstreamer1.0-plugins-good gstreamer1.0-pipewire libnotify-bin zenity"
  elif command -v pacman >/dev/null 2>&1; then
    echo "    Arch tip: sudo pacman -S ffmpeg xorg-xkbcomp pipewire-pulse gst-plugins-good gst-plugin-pipewire libnotify pyside6"
  fi
fi

# Firewall guidance / optional opening
if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
  if [[ "${OPEN_FIREWALL}" == "true" ]]; then
    info "Opening UDP port ${PORT} in firewalld..."
    sudo firewall-cmd --permanent --add-port="${PORT}/udp"
    sudo firewall-cmd --reload
    ok "Opened ${PORT}/udp in firewalld"
  elif ! firewall-cmd --query-port="${PORT}/udp" >/dev/null 2>&1; then
    warn "Firewalld is active — allow QUIC UDP port ${PORT} with:"
    echo "    sudo firewall-cmd --permanent --add-port=${PORT}/udp && sudo firewall-cmd --reload"
  fi
elif command -v ufw >/dev/null 2>&1 && sudo -n ufw status 2>/dev/null | grep -q "Status: active"; then
  if [[ "${OPEN_FIREWALL}" == "true" ]]; then
    info "Opening UDP port ${PORT} in ufw..."
    sudo ufw allow "${PORT}/udp"
    ok "Opened ${PORT}/udp in ufw"
  else
    warn "UFW is active — allow QUIC UDP port ${PORT} with:"
    echo "    sudo ufw allow ${PORT}/udp"
  fi
fi

# Remind user if ~/.local/bin is not in PATH
if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
  warn "Add ${BIN_DIR} to your PATH (e.g. in ~/.bashrc or ~/.zshrc):"
  echo "    export PATH=\"\${HOME}/.local/bin:\${PATH}\""
fi

LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
echo ""
printf "${GREEN}${BOLD}Maxgus-mirror is installed and running!${RESET}\n"
echo "  Host:   ${HOST_SAN}${LAN_IP:+ (${LAN_IP})}:${PORT}/udp"
echo "  Tray:   Click the Maxgus-mirror icon in your system tray to:"
echo "            • Accept/Deny incoming Mac pairing requests"
echo "            • Choose which apps & categories are exported"
echo "            • Pause, Resume, Restart, or Quit the service"
echo "  CLI:    ${BIN_DIR}/maxgus-mirror-daemon pair   (mint a one-time token)"
echo "  Logs:   journalctl --user -u maxgus-mirror -f"
