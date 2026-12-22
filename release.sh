#!/usr/bin/env bash
# release.sh — собрать PS5 Trident, упаковать .app и выпустить релиз на GitHub.
# Использование: ./release.sh <версия> [--notes "доп. текст"]
#   ./release.sh 1.1.0
# Шаги: поднять версию в Info.plist → build.sh → ditto zip → коммит+пуш → gh release.
# Существующие пользователи получат бейдж «Обновить!», когда тег окажется новее их версии.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-}"
EXTRA_NOTES=""
if [[ "${2:-}" == "--notes" ]]; then EXTRA_NOTES="${3:-}"; fi

if [[ -z "$VERSION" || "$VERSION" == --* ]]; then
  echo "Использование: ./release.sh <версия> [--notes \"текст\"]   например ./release.sh 1.1.0" >&2
  exit 1
fi
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "✗ Версия должна быть числовой, например 1.1.0 (без 'v')." >&2
  exit 1
fi

TAG="v$VERSION"
REPO="goryachy/ps5-trident"
APP="PS5 Trident.app"
PLIST="$APP/Contents/Info.plist"
OUT="dist"
ZIP="$OUT/PS5-Trident-$VERSION-macos-universal.zip"

# --- проверки окружения -------------------------------------------------------
command -v gh >/dev/null       || { echo "✗ нет gh (brew install gh)"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "✗ gh не залогинен (gh auth login)"; exit 1; }
[[ -f "$PLIST" ]]              || { echo "✗ нет $PLIST — запусти из папки проекта"; exit 1; }
if git rev-parse "$TAG" >/dev/null 2>&1 || gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  echo "✗ релиз/тег $TAG уже существует. Подними номер версии." >&2
  exit 1
fi

CUR="$(git branch --show-current)"
[[ "$CUR" == "main" ]] || echo "⚠ текущая ветка '$CUR' (не main) — релиз нацелится на main."

# --- changelog из коммитов с прошлого тега -----------------------------------
PREV="$(git describe --tags --abbrev=0 2>/dev/null || true)"
if [[ -n "$PREV" ]]; then
  CHANGES="$(git log --no-merges --pretty='- %s' "$PREV"..HEAD 2>/dev/null | grep -v -i '^- release ' || true)"
  RANGE_NOTE="Changes since **$PREV**:"
else
  CHANGES="$(git log --no-merges --pretty='- %s' 2>/dev/null | grep -v -i '^- release ' || true)"
  RANGE_NOTE="Changes:"
fi
[[ -n "$CHANGES" ]] || CHANGES="- Maintenance release."

# --- 1. версия ----------------------------------------------------------------
echo "→ Версия $VERSION в Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
                        -c "Set :CFBundleVersion $VERSION" "$PLIST"

# --- 2. сборка ----------------------------------------------------------------
echo "→ Сборка"
./build.sh

# --- 3. упаковка (ditto сохраняет подпись и права бандла) ---------------------
echo "→ Упаковка $ZIP"
mkdir -p "$OUT"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

# --- 4. коммит версии + пуш ---------------------------------------------------
echo "→ Коммит версии и пуш"
git add "$PLIST"
git commit -q -m "Release $TAG

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>" || echo "  (нет изменений версии для коммита)"
git push origin HEAD:main

# --- 5. заметки к релизу ------------------------------------------------------
NOTES_FILE="$OUT/notes-$VERSION.md"
{
  cat <<EOF
**PS5 Trident $VERSION** — native macOS app that installs PS5 jailbreaks on firmware **14.xx** and bundles an ELF payload loader with repository, version and backup tracking.

### Download & run
1. Download **\`$(basename "$ZIP")\`** below and unzip it.
2. Move **PS5 Trident.app** to \`/Applications\`.
3. Ad-hoc signed (not notarized), so clear the quarantine once, then open normally:
   \`\`\`
   xattr -dr com.apple.quarantine "/Applications/PS5 Trident.app"
   \`\`\`
   Universal binary (Apple Silicon + Intel), macOS 13+.

EOF
  [[ -n "$EXTRA_NOTES" ]] && printf '%s\n\n' "$EXTRA_NOTES"
  printf '### %s\n%s\n\n' "$RANGE_NOTE" "$CHANGES"
  cat <<'EOF'
### Firmware support
Kraken **14.00 / 14.10** · ElNino **14.22 / 14.23**. Firmware above 14.23 is not supported.

> Existing users: the app checks this repo automatically and shows an **Update** badge when a newer release is out.
EOF
} > "$NOTES_FILE"

# --- 6. релиз -----------------------------------------------------------------
echo "→ Создаю релиз $TAG"
gh release create "$TAG" "$ZIP" \
  --repo "$REPO" --target main \
  --title "PS5 Trident $VERSION" \
  --notes-file "$NOTES_FILE"

echo "✓ Готово: https://github.com/$REPO/releases/tag/$TAG"
