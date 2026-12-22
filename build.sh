#!/bin/bash
# Сборка PS5 Trident как universal-бинаря (Apple Silicon + Intel) и упаковка в .app.
# Требует Command Line Tools (swiftc, lipo, codesign). Запуск: ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

SRC="KrakenHelper.swift"       # имя исходника оставлено прежним (dev-сторона)
APP="PS5 Trident.app"
EXE="PS5 Trident"              # исполняемый файл внутри бандла (= CFBundleExecutable)
TARGET_MIN="13.0"             # минимальная поддерживаемая macOS
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Отфильтровываем ложноположительный диагноз @main, штатный deprecation onChange
# и предупреждение линкера про x86_64-слайс compat-packs (ограничение Command Line Tools).
filter() { grep -iE "error:|warning:" | grep -viE "main attribute cannot be used|onChange\(of:perform:\) was deprecated|libswiftCompatibilityPacks" || true; }

echo "→ arm64"
swiftc -O -parse-as-library "$SRC" -target "arm64-apple-macosx${TARGET_MIN}"  -o "$TMP/arm64"  2>&1 | filter
echo "→ x86_64"
swiftc -O -parse-as-library "$SRC" -target "x86_64-apple-macosx${TARGET_MIN}" -o "$TMP/x86_64" 2>&1 | filter

echo "→ lipo (universal)"
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$APP/Contents/MacOS/$EXE"
lipo -archs "$APP/Contents/MacOS/$EXE"

echo "→ подпись"
codesign --force --deep --sign - "$APP"
codesign --verify "$APP"
echo "✓ готово: $APP ($(lipo -archs "$APP/Contents/MacOS/$EXE"))"
