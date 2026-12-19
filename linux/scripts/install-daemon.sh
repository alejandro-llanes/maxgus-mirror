#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LINUX_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_DIR="${HOME}/.local/bin"
UNIT_DIR="${HOME}/.config/systemd/user"
CONF_DIR="${HOME}/.config/maxgus-mirror"
AUTOSTART_DIR="${HOME}/.config/autostart"
APPS_DIR="${HOME}/.local/share/applications"
START_TRAY=true

for arg in "$@"; do
  case "${arg}" in
    --no-tray)
      START_TRAY=false
      ;;
    -h|--help)
      cat <<EOF
Usage: $(basename "$0") [--no-tray]

Builds and installs maxgus-mirror-daemon + maxgus-mirror-tray from source,
configures systemd --user + linger, and installs the XDG tray autostart entry.
EOF
      exit 0
      ;;
  esac
done

export PATH="${HOME}/.cargo/bin:${PATH}"

echo "==> Building maxgus-mirror-daemon & maxgus-mirror-tray (release)..."
cargo build --release --manifest-path "${LINUX_DIR}/Cargo.toml" -p maxgus-daemon -p maxgus-tray

echo "==> Installing binaries to ${BIN_DIR}..."
mkdir -p "${BIN_DIR}" "${UNIT_DIR}" "${CONF_DIR}" "${AUTOSTART_DIR}" "${APPS_DIR}"
chmod 700 "${CONF_DIR}"

# Stop running processes first so replacing binaries never hits ETXTBSY.
systemctl --user stop maxgus-mirror.service 2>/dev/null || true
pkill -f '/maxgus-mirror-tray' 2>/dev/null || true
sleep 0.2

install -m 0755 "${LINUX_DIR}/target/release/maxgus-mirror-daemon" "${BIN_DIR}/maxgus-mirror-daemon"
install -m 0755 "${LINUX_DIR}/target/release/maxgus-mirror-tray" "${BIN_DIR}/maxgus-mirror-tray"

echo "==> Installing systemd --user unit..."
install -m 0644 "${LINUX_DIR}/systemd/maxgus-mirror.service" "${UNIT_DIR}/maxgus-mirror.service"

if [[ ! -f "${CONF_DIR}/daemon.env" ]]; then
  HOST_SAN="$(hostname -s 2>/dev/null || echo localhost)"
  cat > "${CONF_DIR}/daemon.env" <<EOF
# Optional overrides for maxgus-mirror.service
RUST_LOG=info
MAXGUS_LISTEN=0.0.0.0:9443
MAXGUS_SAN=${HOST_SAN}
EOF
  chmod 0600 "${CONF_DIR}/daemon.env"
fi

echo "==> Installing system tray autostart & launcher entry..."
sed "s|%h|${HOME}|g" "${LINUX_DIR}/systemd/maxgus-mirror-tray.desktop" \
  > "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop"
cp "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop" "${APPS_DIR}/maxgus-mirror-tray.desktop"
chmod 0644 "${AUTOSTART_DIR}/maxgus-mirror-tray.desktop" "${APPS_DIR}/maxgus-mirror-tray.desktop"

echo "==> Enabling and starting maxgus-mirror.service..."
systemctl --user daemon-reload
systemctl --user enable --now maxgus-mirror.service

LINGER="$(loginctl show-user "${USER}" -p Linger --value 2>/dev/null || echo unknown)"
if [[ "${LINGER}" != "yes" ]]; then
  echo "==> Attempting to enable systemd lingering for ${USER}..."
  if ! loginctl enable-linger "${USER}" 2>/dev/null; then
    echo "    Note: enabling linger requires sudo on this host. Run once:"
    echo "      sudo loginctl enable-linger ${USER}"
  fi
fi

if [[ "${START_TRAY}" == "true" ]]; then
  SESSION_GUI_ENV="$(systemctl --user show-environment 2>/dev/null | grep -E '^(WAYLAND_DISPLAY|DISPLAY|XDG_SESSION_TYPE|XDG_CURRENT_DESKTOP|XAUTHORITY|DBUS_SESSION_BUS_ADDRESS)=' || true)"
  if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}${SESSION_GUI_ENV}" ]]; then
    echo "==> Starting maxgus-mirror-tray in background..."
    if command -v systemd-run >/dev/null 2>&1; then
      systemd-run --user --quiet --collect --unit="maxgus-mirror-tray-$$" "${BIN_DIR}/maxgus-mirror-tray" 2>/dev/null \
        || { nohup "${BIN_DIR}/maxgus-mirror-tray" >/dev/null 2>&1 & disown 2>/dev/null || true; }
    else
      nohup "${BIN_DIR}/maxgus-mirror-tray" >/dev/null 2>&1 &
      disown 2>/dev/null || true
    fi
  fi
fi

echo ""
systemctl --user --no-pager status maxgus-mirror.service
