#!/bin/bash
# Nainstaluje (nebo přeinstaluje) aplikaci Podobné fotky z posledního vydání na GitHubu.
# Použití v Terminálu:
#   curl -fsSL https://raw.githubusercontent.com/Luboshort/PodobneFotky/main/install.sh | bash
set -euo pipefail

REPO="Luboshort/PodobneFotky"
APP_NAME="Podobné fotky.app"
BIN="PodobneFotky"
URL="https://github.com/${REPO}/releases/latest/download/PodobneFotky.zip"

if [[ "$(uname)" != "Darwin" ]]; then
  echo "Tato aplikace je jen pro macOS."
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

echo "Stahuji poslední verzi aplikace Podobné fotky…"
curl -fL --progress-bar -o "${TMP}/PodobneFotky.zip" "${URL}"

ditto -x -k "${TMP}/PodobneFotky.zip" "${TMP}/app"
SRC="$(find "${TMP}/app" -maxdepth 1 -name '*.app' -print -quit)"
if [[ -z "${SRC}" ]]; then
  echo "Ve staženém archivu není aplikace."
  exit 1
fi

# Do /Applications, když jde zapisovat, jinak do ~/Applications.
if [[ -w /Applications ]]; then
  DEST_DIR="/Applications"
else
  DEST_DIR="${HOME}/Applications"
  mkdir -p "${DEST_DIR}"
fi
DEST="${DEST_DIR}/${APP_NAME}"

# Ukončit běžící aplikaci.
if pgrep -x "${BIN}" >/dev/null 2>&1; then
  echo "Ukončuji běžící aplikaci…"
  osascript -e 'quit app id "io.github.luboshort.podobnefotky"' >/dev/null 2>&1 || true
  sleep 2
  pkill -x "${BIN}" 2>/dev/null || true
fi

rm -rf "${DEST}"
ditto "${SRC}" "${DEST}"
# Aplikace není podepsaná certifikátem Apple – odstraníme příznak „staženo z internetu“.
xattr -cr "${DEST}"

VERSION="$(defaults read "${DEST}/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "?")"
echo "Nainstalováno: ${DEST} (verze ${VERSION})"
open "${DEST}"
