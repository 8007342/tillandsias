#!/bin/bash
# v56.10.18.1 macOS smoke: 1788-qlwq slice 12 (FLUTTER-NO-CDN), and the build
# that slices 10/11 then open. Kumbia-shaped: a stock `flutter create` web app
# built through the forge's flutter wrapper.
set -u
OUT_DIR="$PWD/smoke-kumbia"; mkdir -p "$OUT_DIR"
exec > >(tee "$OUT_DIR/out-flutter.txt") 2>&1
verdict() { printf 'ARM %s %s %s\n' "$1" "$2" "$3"; }
echo "date=$(date -u +%FT%TZ) flutter=$(command -v flutter)"
cd "$OUT_DIR" || exit 1
rm -rf kumbia
flutter create --platforms=web --project-name kumbia kumbia 2>&1 | tail -3
cd kumbia || exit 1
flutter build web --release 2>&1 | tee ../build-web.log | tail -15
B=build/web
ls "$B" 2>&1 | tr '\n' ' '; echo
ls "$B/canvaskit" 2>&1 | head -5
grep -o 'useLocalCanvasKit[^,}]*' "$B"/flutter_bootstrap.js "$B"/index.html 2>/dev/null | head -3
grep -o 'no-web-resources-cdn' ../build-web.log | head -1
GS="$(grep -l 'gstatic' "$B"/flutter_bootstrap.js "$B"/index.html 2>/dev/null)"
echo "files naming gstatic: ${GS:-none}"
if grep -q 'useLocalCanvasKit[^,}]*true' "$B"/flutter_bootstrap.js 2>/dev/null && [ -d "$B/canvaskit" ]; then
  verdict 12 PASS "build web defaulted to SDK-served CanvasKit (useLocalCanvasKit:true, canvaskit/ bundled)"
else verdict 12 FAIL "no useLocalCanvasKit:true in flutter_bootstrap.js"; fi
echo "app_dir for publish_local: smoke-kumbia/kumbia/build/web"
echo "done=$(date -u +%FT%TZ)"
