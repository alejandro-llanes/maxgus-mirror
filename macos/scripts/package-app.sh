#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${MACOS_DIR}/dist"
APP_NAME="Maxgus-mirror"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
INSTALL_TO_APPS=false
SIGN_IDENTITY=""
APP_VERSION="1.1.2"

for arg in "$@"; do
  case "${arg}" in
    --install)
      INSTALL_TO_APPS=true
      ;;
    --sign=*)
      SIGN_IDENTITY="${arg#--sign=}"
      ;;
    --version=*)
      APP_VERSION="${arg#--version=}"
      APP_VERSION="${APP_VERSION#v}"
      ;;
    -h|--help)
      cat <<EOF
Usage: $(basename "$0") [--install] [--sign=<codesign-identity>] [--version=<semver>]

Builds release MaxgusMirrorApp + MaxgusAppProxy + mxmcli, creates macos/dist/Maxgus-mirror.app
with Info.plist and AppIcon.icns, and signs the bundle.
  --install      Also install to /Applications/Maxgus-mirror.app and ~/.local/bin/mxmcli
  --sign=...     Override codesign identity (auto-detects Apple Development or ad-hoc '-')
  --version=...  Stamp CFBundleShortVersionString (default: 1.0.0)
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 1
      ;;
  esac
done

echo "==> Building release binaries (MaxgusMirrorApp, MaxgusAppProxy & mxmcli)..."
swift build -c release --package-path "${MACOS_DIR}"
BIN_DIR="$(swift build -c release --package-path "${MACOS_DIR}" --show-bin-path)"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_DIR}/MaxgusMirrorApp" "${APP_BUNDLE}/Contents/MacOS/MaxgusMirrorApp"
cp "${BIN_DIR}/MaxgusAppProxy" "${APP_BUNDLE}/Contents/MacOS/MaxgusAppProxy"
cp "${BIN_DIR}/mxmcli" "${APP_BUNDLE}/Contents/MacOS/mxmcli"
chmod 0755 \
  "${APP_BUNDLE}/Contents/MacOS/MaxgusMirrorApp" \
  "${APP_BUNDLE}/Contents/MacOS/MaxgusAppProxy" \
  "${APP_BUNDLE}/Contents/MacOS/mxmcli"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Maxgus-mirror</string>
    <key>CFBundleExecutable</key>
    <string>MaxgusMirrorApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.maxgus.mirror</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Maxgus-mirror</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Maxgus-mirror connects over your local network via QUIC + mTLS to discover and stream remote Linux Wayland applications.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Maxgus-mirror forwards your chosen Mac microphone to remote Linux applications when microphone forwarding is enabled.</string>
    <key>NSCameraUsageDescription</key>
    <string>Maxgus-mirror forwards your chosen Mac camera to a virtual webcam on your remote Linux host when camera forwarding is enabled.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Maxgus-mirror accesses folders you explicitly share so remote Linux applications can open and save files directly to your Mac.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Maxgus-mirror accesses folders you explicitly share so remote Linux applications can open and save files directly to your Mac.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Maxgus-mirror accesses folders you explicitly share so remote Linux applications can open and save files directly to your Mac.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "==> Generating AppIcon.icns..."
ICON_WORK="$(mktemp -d)"
trap 'rm -rf "${ICON_WORK}"' EXIT
ICONSET="${ICON_WORK}/AppIcon.iconset"
mkdir -p "${ICONSET}"

swift - "${ICON_WORK}/icon_1024.png" <<'SWIFT'
import AppKit
import CoreGraphics

let outPath = CommandLine.arguments[1]
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }

let rect = CGRect(x: 48, y: 48, width: size - 96, height: size - 96)
let bgPath = CGPath(roundedRect: rect, cornerWidth: 210, cornerHeight: 210, transform: nil)
ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()

let colors = [
    CGColor(red: 0.08, green: 0.14, blue: 0.28, alpha: 1.0),
    CGColor(red: 0.15, green: 0.36, blue: 0.62, alpha: 1.0),
    CGColor(red: 0.10, green: 0.58, blue: 0.66, alpha: 1.0),
] as CFArray
if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(grad, start: CGPoint(x: 48, y: 976), end: CGPoint(x: 976, y: 48), options: [])
}
ctx.restoreGState()

// Subtle overlapping dual-window glyph symbolizing Linux -> macOS mirroring
let backWin = CGPath(roundedRect: CGRect(x: 210, y: 370, width: 450, height: 330), cornerWidth: 36, cornerHeight: 36, transform: nil)
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
ctx.addPath(backWin)
ctx.fillPath()
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.55))
ctx.setLineWidth(14)
ctx.addPath(backWin)
ctx.strokePath()

let frontWin = CGPath(roundedRect: CGRect(x: 364, y: 260, width: 450, height: 330), cornerWidth: 36, cornerHeight: 36, transform: nil)
ctx.setFillColor(CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.95))
ctx.addPath(frontWin)
ctx.fillPath()

// Traffic-light dots on front macOS window
let dots: [(CGFloat, CGColor)] = [
    (412, CGColor(red: 0.98, green: 0.38, blue: 0.34, alpha: 1)),
    (452, CGColor(red: 0.99, green: 0.74, blue: 0.24, alpha: 1)),
    (492, CGColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)),
]
for (cx, color) in dots {
    ctx.setFillColor(color)
    ctx.fillEllipse(in: CGRect(x: cx - 12, y: 540, width: 24, height: 24))
}

// Terminal chevron inside front window
ctx.setStrokeColor(CGColor(red: 0.11, green: 0.24, blue: 0.44, alpha: 1.0))
ctx.setLineWidth(26)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.move(to: CGPoint(x: 440, y: 458))
ctx.addLine(to: CGPoint(x: 515, y: 405))
ctx.addLine(to: CGPoint(x: 440, y: 352))
ctx.strokePath()
ctx.move(to: CGPoint(x: 555, y: 352))
ctx.addLine(to: CGPoint(x: 685, y: 352))
ctx.strokePath()

guard let cgImg = ctx.makeImage() else { exit(1) }
let rep = NSBitmapImageRep(cgImage: cgImg)
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: outPath))
SWIFT

for sz in 16 32 128 256 512; do
  sips -z "${sz}" "${sz}" "${ICON_WORK}/icon_1024.png" --out "${ICONSET}/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "${sz2}" "${sz2}" "${ICON_WORK}/icon_1024.png" --out "${ICONSET}/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "${ICONSET}" -o "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

if [[ -z "${SIGN_IDENTITY}" ]]; then
  AUTO_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/{print $2; exit}' || true)"
  if [[ -n "${AUTO_ID}" ]]; then
    SIGN_IDENTITY="${AUTO_ID}"
  else
    SIGN_IDENTITY="-"
  fi
fi

ENTITLEMENTS_PLIST="${ICON_WORK}/entitlements.plist"
cat > "${ENTITLEMENTS_PLIST}" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.camera</key>
    <true/>
    <key>com.apple.security.device.audio-input</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Code-signing bundle with identity: ${SIGN_IDENTITY} (with camera & audio-input entitlements)"
codesign --force --options runtime --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}/Contents/MacOS/mxmcli" 2>/dev/null \
  || codesign --force --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}/Contents/MacOS/mxmcli"
codesign --force --options runtime --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}/Contents/MacOS/MaxgusAppProxy" 2>/dev/null \
  || codesign --force --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}/Contents/MacOS/MaxgusAppProxy"
codesign --force --options runtime --entitlements "${ENTITLEMENTS_PLIST}" --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}" 2>/dev/null \
  || codesign --force --entitlements "${ENTITLEMENTS_PLIST}" --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo "==> Packaged successfully: ${APP_BUNDLE}"

if [[ "${INSTALL_TO_APPS}" == "true" ]]; then
  if [[ -w "/Applications" ]]; then
    TARGET_APPS_DIR="/Applications"
    rm -rf "${HOME}/Applications/${APP_NAME}.app"
  else
    TARGET_APPS_DIR="${HOME}/Applications"
    mkdir -p "${TARGET_APPS_DIR}"
  fi
  mkdir -p "${HOME}/.local/bin"
  rm -rf "${TARGET_APPS_DIR}/${APP_NAME}.app"
  cp -R "${APP_BUNDLE}" "${TARGET_APPS_DIR}/${APP_NAME}.app"
  ln -sf "${TARGET_APPS_DIR}/${APP_NAME}.app/Contents/MacOS/mxmcli" "${HOME}/.local/bin/mxmcli"
  echo "==> Installed to ${TARGET_APPS_DIR}/${APP_NAME}.app"
  echo "==> Linked CLI to ${HOME}/.local/bin/mxmcli"
fi
