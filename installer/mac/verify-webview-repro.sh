#!/usr/bin/env bash
# Real WKWebView download scenarios in a temporary app.
# Does not quit, replace, or talk to the installed Facet.app or the photo library.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
WORK="$(mktemp -d /tmp/facet-webview-repro.XXXXXX)"
APP="$WORK/Facet.app"
SRC_JPEG="$SCRIPT_DIR/batch-repro/files/photo-a.jpg"

cleanup() {
  local rc=$?
  if [[ "$rc" -ne 0 || -n "${KEEP_REPRO:-}" ]]; then
    echo "Journaux conservés: $WORK" >&2
    return
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "Build test bundle → $APP"
FACET_BUNDLE_ID="ca.bolet777.facet.viewer.repro" \
  bash "$SCRIPT_DIR/build-facet-app.sh" "$APP" >/tmp/facet-webview-repro-build.log

id="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
[[ "$id" == "ca.bolet777.facet.viewer.repro" ]]

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

run_mode() {
  local mode="$1"
  local dest="$WORK/$mode"
  local port
  mkdir -p "$dest"
  port="$(free_port)"
  echo "=== $mode (port $port) ===" >&2
  FACET_APP="$APP" \
    FACET_BATCH_REPRO_MODE="$mode" \
    FACET_BATCH_REPRO_DIR="$dest" \
    FACET_BATCH_REPRO_PORT="$port" \
    FACET_BATCH_REPRO_LOG="$dest/run.log" \
    FACET_BATCH_REPRO_ERR="$dest/run.err" \
    bash "$SCRIPT_DIR/run-batch-repro.sh" >&2
  printf '%s' "$dest"
}

cmp_jpeg() {
  local file="$1"
  cmp -s "$file" "$SRC_JPEG"
}

batch_dest="$(run_mode batch)"
cmp_jpeg "$batch_dest/photo-a.jpg"
cmp_jpeg "$batch_dest/photo-b.jpg"
cmp_jpeg "$batch_dest/photo-c.jpg"
echo "OK   batch bytes"

twice_dest="$(run_mode twice)"
twice_count="$(find "$twice_dest" -maxdepth 1 -type f -name 'photo-*.jpg' | wc -l | tr -d ' ')"
[[ "$twice_count" == "6" ]]
while IFS= read -r file; do
  cmp_jpeg "$file"
done < <(find "$twice_dest" -maxdepth 1 -type f -name 'photo-*.jpg')
echo "OK   two successive batches"

cancel_dest="$(run_mode cancel)"
[[ -f "$cancel_dest/photo-a.jpg" ]]
[[ ! -f "$cancel_dest/photo-b.jpg" ]]
[[ ! -f "$cancel_dest/photo-c.jpg" ]]
grep -q 'annulation' "$cancel_dest/run.err"
cmp_jpeg "$cancel_dest/photo-a.jpg"
echo "OK   cancel keeps the first file only"

single_dest="$(run_mode single)"
cmp_jpeg "$single_dest/photo-a.jpg"
echo "OK   single download"

csv_dest="$(run_mode csv)"
grep -q 'name,value' "$csv_dest/export.csv"
grep -q 'alpha,1' "$csv_dest/export.csv"
echo "OK   csv export"
echo "WKWebView repro passed ($WORK cleaned unless KEEP_REPRO=1)"
