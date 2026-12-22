#!/bin/bash
# Sestaví „Podobné fotky.app“. Číslo verze bere ze souboru VERSION.
#   ./build.sh            sestaví a spustí
#   ./build.sh --no-open  jen sestaví (používá release.sh)
# Potřebuje macOS 13+ a Xcode Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(tr -d '[:space:]' < VERSION)"
APP="Podobné fotky.app"
BIN="PodobneFotky"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Chybí překladač Swift. Spusťte:  xcode-select --install  a pak tento skript znovu."
  exit 1
fi

cat > Version.swift <<SWIFT
// Vygenerováno skriptem build.sh ze souboru VERSION – neupravujte ručně.
let appVersion = "${VERSION}"
SWIFT

echo "Překládám verzi ${VERSION}…"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library PodobneFotky.swift Version.swift -o "${APP}/Contents/MacOS/${BIN}"

# Ikona: z AppIcon.png (1024 × 1024) vytvoří AppIcon.icns.
if [[ -f AppIcon.png ]]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "${ICONSET}" "${APP}/Contents/Resources"
  for s in 16 32 128 256 512; do
    sips -z "${s}" "${s}" AppIcon.png --out "${ICONSET}/icon_${s}x${s}.png" >/dev/null
    sips -z "$((s * 2))" "$((s * 2))" AppIcon.png --out "${ICONSET}/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "${ICONSET}" -o "${APP}/Contents/Resources/AppIcon.icns"
  rm -rf "$(dirname "${ICONSET}")"
fi

cat > "${APP}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Podobné fotky</string>
  <key>CFBundleDisplayName</key><string>Podobné fotky</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>${BIN}</string>
  <key>CFBundleIdentifier</key><string>io.github.luboshort.podobnefotky</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

codesign --force --sign - "${APP}" >/dev/null 2>&1 || true

echo "Hotovo: $(pwd)/${APP} (verze ${VERSION})"
if [[ "${1:-}" != "--no-open" ]]; then open "${APP}"; fi
