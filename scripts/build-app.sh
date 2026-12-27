#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${ROOT}/Freefall.app"
BIN_SRC="${ROOT}/swift/FreefallEngine/.build/release/freefall-app"
ICON_PNG="${ROOT}/assets/AppIcon.png"

if [[ ! -x "${BIN_SRC}" ]]; then
  echo "Error: ${BIN_SRC} not found. Run 'npm run build:swift' first." >&2
  exit 1
fi

rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

cp "${BIN_SRC}" "${APP_DIR}/Contents/MacOS/Freefall"
chmod +x "${APP_DIR}/Contents/MacOS/Freefall"

if [[ -f "${ICON_PNG}" ]]; then
  ICONSET_DIR="$(mktemp -d "${TMPDIR:-/tmp}/freefall-icon.XXXXXX")/AppIcon.iconset"
  mkdir -p "${ICONSET_DIR}"
  trap 'rm -rf "$(dirname "${ICONSET_DIR}")"' EXIT

  sips -z 16 16     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_16x16.png"      >/dev/null
  sips -z 32 32     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_16x16@2x.png"   >/dev/null
  sips -z 32 32     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_32x32.png"      >/dev/null
  sips -z 64 64     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_32x32@2x.png"   >/dev/null
  sips -z 128 128   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_128x128.png"    >/dev/null
  sips -z 256 256   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_256x256.png"    >/dev/null
  sips -z 512 512   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_512x512.png"    >/dev/null
  cp "${ICON_PNG}" "${ICONSET_DIR}/icon_512x512@2x.png"

  iconutil -c icns "${ICONSET_DIR}" -o "${APP_DIR}/Contents/Resources/AppIcon.icns"
  cp "${ICON_PNG}" "${APP_DIR}/Contents/Resources/AppIcon.png"
fi

cat > "${APP_DIR}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Freefall</string>
  <key>CFBundleExecutable</key>
  <string>Freefall</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>dev.freefall.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Freefall</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>FreefallRepoRoot</key>
  <string>${ROOT}</string>
</dict>
</plist>
EOF

# Prefer a stable local signing identity (FREEFALL_CODESIGN_IDENTITY or installed Apple Development /
# "Freefall Local Dev" cert) so macOS TCC permissions survive rebuilds; fall back to ad-hoc signing.
SIGN_ID="${FREEFALL_CODESIGN_IDENTITY:-}"
if [[ -z "${SIGN_ID}" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Freefall Local Dev|Apple Development/ {print $2; exit}' || true)"
fi
if [[ -n "${SIGN_ID}" ]]; then
  codesign --force --deep --sign "${SIGN_ID}" "${APP_DIR}" >/dev/null 2>&1 || true
else
  codesign --force --deep --sign - "${APP_DIR}" >/dev/null 2>&1 || true
fi

echo "Built ${APP_DIR} (signed with: ${SIGN_ID:-ad-hoc})"
