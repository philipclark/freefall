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

ICONSET_TMP_ROOT=""
TMP_WORK_DIR=""
ORIG_USER_KEYCHAINS=()
RESTORE_KEYCHAINS=0

cleanup_build() {
  if [[ "${RESTORE_KEYCHAINS}" -eq 1 && "${#ORIG_USER_KEYCHAINS[@]}" -gt 0 ]]; then
    security list-keychains -d user -s "${ORIG_USER_KEYCHAINS[@]}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${ICONSET_TMP_ROOT}" && -d "${ICONSET_TMP_ROOT}" ]]; then
    rm -rf "${ICONSET_TMP_ROOT}"
  fi
  if [[ -n "${TMP_WORK_DIR}" && -d "${TMP_WORK_DIR}" ]]; then
    rm -rf "${TMP_WORK_DIR}"
  fi
}
trap cleanup_build EXIT

if [[ -f "${ICON_PNG}" ]]; then
  ICONSET_TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/freefall-icon.XXXXXX")"
  ICONSET_DIR="${ICONSET_TMP_ROOT}/AppIcon.iconset"
  mkdir -p "${ICONSET_DIR}"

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

APP_VERSION="0.1.0"
APP_BUILD="1"
if [[ -f "${ROOT}/version.json" ]] && command -v node >/dev/null 2>&1; then
  APP_VERSION="$(node -e 'const v = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String(v.version || "0.1.0"));' "${ROOT}/version.json")"
  APP_BUILD="$(node -e 'const v = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String(v.build || 1));' "${ROOT}/version.json")"
elif [[ -f "${ROOT}/package.json" ]] && command -v node >/dev/null 2>&1; then
  APP_VERSION="$(node -e 'const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String(p.version || "0.1.0"));' "${ROOT}/package.json")"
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
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${APP_BUILD}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Freefall uses your microphone for ultra-fast on-device voice-to-text and live voice commands.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Freefall uses on-device speech recognition to interpret and react to your voice in real time.</string>
  <key>FreefallRepoRoot</key>
  <string>${ROOT}</string>
</dict>
</plist>
EOF

# Preserve macOS TCC permissions (Accessibility, Screen Recording, Microphone) across rebuilds!
# Ad-hoc signatures (`codesign --sign -`) bind TCC to a single build's CDHash, forcing re-approval
# on every rebuild. Instead, prefer:
#   1. Explicit FREEFALL_CODESIGN_IDENTITY (e.g. "Developer ID Application: ..." for distribution)
#   2. Installed trusted Developer ID Application / Apple Development / "Freefall Local Dev" cert
#   3. An auto-provisioned, persistent local code-signing identity in ~/.freefall/signing.keychain-db
#      (zero interactive prompts; embeds a stable `identifier "dev.freefall.app" and certificate leaf = H"..."`
#      Designated Requirement so TCC carries over across every future rebuild on this Mac).
SIGN_ID="${FREEFALL_CODESIGN_IDENTITY:-}"
SIGN_KEYCHAIN=""

if [[ -z "${SIGN_ID}" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development|Freefall Local Dev/ {print $2; exit}' || true)"
fi

if [[ -z "${SIGN_ID}" && -x "$(command -v openssl || true)" ]]; then
  FF_SIGN_DIR="${FREEFALL_SIGNING_DIR:-${HOME}/.freefall}"
  FF_KC="${FF_SIGN_DIR}/signing.keychain-db"
  FF_PASS_FILE="${FF_SIGN_DIR}/signing.keychain.pass"
  mkdir -p "${FF_SIGN_DIR}"
  chmod 700 "${FF_SIGN_DIR}" 2>/dev/null || true

  if [[ ! -f "${FF_KC}" || ! -f "${FF_PASS_FILE}" ]]; then
    rm -f "${FF_KC}" "${FF_PASS_FILE}"
    KC_PASS="$(openssl rand -hex 24)"
    (umask 077 && printf '%s' "${KC_PASS}" > "${FF_PASS_FILE}")
    security create-keychain -p "${KC_PASS}" "${FF_KC}"
    security set-keychain-settings "${FF_KC}"
    security unlock-keychain -p "${KC_PASS}" "${FF_KC}"

    TMP_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/freefall-sign.XXXXXX")"
    cat > "${TMP_WORK_DIR}/cert.cnf" <<'CERT_EOF'
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_cs
prompt             = no

[ req_dn ]
CN = Freefall Local Dev

[ v3_cs ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CERT_EOF

    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "${TMP_WORK_DIR}/key.pem" \
      -out "${TMP_WORK_DIR}/cert.pem" \
      -days 3650 \
      -config "${TMP_WORK_DIR}/cert.cnf" >/dev/null 2>&1

    openssl pkcs12 -export -legacy \
      -inkey "${TMP_WORK_DIR}/key.pem" \
      -in "${TMP_WORK_DIR}/cert.pem" \
      -out "${TMP_WORK_DIR}/cert.p12" \
      -passout "pass:${KC_PASS}" 2>/dev/null || \
    openssl pkcs12 -export \
      -inkey "${TMP_WORK_DIR}/key.pem" \
      -in "${TMP_WORK_DIR}/cert.pem" \
      -out "${TMP_WORK_DIR}/cert.p12" \
      -passout "pass:${KC_PASS}" >/dev/null 2>&1

    security import "${TMP_WORK_DIR}/cert.p12" \
      -k "${FF_KC}" \
      -P "${KC_PASS}" \
      -T /usr/bin/codesign \
      -T /usr/bin/security >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "${KC_PASS}" "${FF_KC}" >/dev/null
    rm -rf "${TMP_WORK_DIR}"
    TMP_WORK_DIR=""
  else
    KC_PASS="$(cat "${FF_PASS_FILE}")"
    security unlock-keychain -p "${KC_PASS}" "${FF_KC}" >/dev/null 2>&1 || true
  fi

  FF_SHA1="$(security find-identity -p codesigning "${FF_KC}" 2>/dev/null | awk '/Freefall Local Dev/ {print $2; exit}' || true)"
  if [[ -n "${FF_SHA1}" ]]; then
    while IFS= read -r line; do
      kc_path="$(printf '%s\n' "${line}" | sed -n 's/^[[:space:]]*"\(.*\)"$/\1/p')"
      [[ -n "${kc_path}" ]] && ORIG_USER_KEYCHAINS+=("${kc_path}")
    done < <(security list-keychains -d user)
    if [[ "${#ORIG_USER_KEYCHAINS[@]}" -gt 0 ]]; then
      security list-keychains -d user -s "${ORIG_USER_KEYCHAINS[@]}" "${FF_KC}"
      RESTORE_KEYCHAINS=1
    fi
    SIGN_ID="${FF_SHA1}"
    SIGN_KEYCHAIN="${FF_KC}"
  fi
fi

if [[ -n "${SIGN_ID}" ]]; then
  if [[ -n "${SIGN_KEYCHAIN}" ]]; then
    codesign --force --deep --keychain "${SIGN_KEYCHAIN}" --sign "${SIGN_ID}" "${APP_DIR}"
    SIGN_LABEL="Freefall Local Dev (${SIGN_ID:0:12}…)"
  else
    codesign --force --deep --sign "${SIGN_ID}" "${APP_DIR}"
    SIGN_LABEL="${SIGN_ID}"
  fi
else
  codesign --force --deep --sign - "${APP_DIR}"
  SIGN_LABEL="ad-hoc"
fi

echo "Built ${APP_DIR} v${APP_VERSION} (build ${APP_BUILD}) (signed with: ${SIGN_LABEL})"
