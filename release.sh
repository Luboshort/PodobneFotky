#!/bin/bash
# Vydá novou verzi na GitHub:  ./release.sh "Co je nového"
# Předtím zvyšte číslo v souboru VERSION (např. 1.0 → 1.1).
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(tr -d '[:space:]' < VERSION)"
TAG="v${VERSION}"
NOTES="${1:-Verze ${VERSION}}"
ZIP="PodobneFotky.zip"   # pevný název – na něj odkazuje install.sh

command -v gh >/dev/null 2>&1 || { echo "Chybí GitHub CLI. Nainstalujte:  brew install gh"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Nejste přihlášen ke GitHubu. Spusťte:  gh auth login"; exit 1; }

if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null || gh release view "${TAG}" >/dev/null 2>&1; then
  echo "Verze ${VERSION} už je vydaná. Zvyšte číslo v souboru VERSION a spusťte znovu."
  exit 1
fi

./build.sh --no-open

echo "Balím ${ZIP}…"
rm -f "${ZIP}"
ditto -c -k --keepParent "Podobné fotky.app" "${ZIP}"

git add -A
git commit -m "Verze ${VERSION}" || echo "(žádné nové změny ke commitu)"
git tag -a "${TAG}" -m "Verze ${VERSION}"
git push origin HEAD
git push origin "${TAG}"

gh release create "${TAG}" "${ZIP}" --title "Podobné fotky ${VERSION}" --notes "${NOTES}"
rm -f "${ZIP}"

echo
echo "Vydáno: $(gh repo view --json url -q .url)/releases/tag/${TAG}"
