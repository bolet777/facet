#!/usr/bin/env bash
# Génère Facet.icns depuis Facet.png (transparence conservée, pas de masque ajouté).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE="$SCRIPT_DIR/Facet.png"
OUT_ICNS="$SCRIPT_DIR/Facet.icns"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/facet-iconset.XXXXXX")"

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

if [[ ! -f "$SOURCE" ]]; then
  echo "Icône source introuvable: $SOURCE" >&2
  exit 1
fi

ICONSET="$WORK/Facet.iconset"
mkdir -p "$ICONSET"

gen() {
  local name="$1" px="$2"
  sips -z "$px" "$px" "$SOURCE" --out "$ICONSET/$name" >/dev/null
}

gen icon_16x16.png 16
gen icon_16x16@2x.png 32
gen icon_32x32.png 32
gen icon_32x32@2x.png 64
gen icon_128x128.png 128
gen icon_128x128@2x.png 256
gen icon_256x256.png 256
gen icon_256x256@2x.png 512
gen icon_512x512.png 512
gen icon_512x512@2x.png 1024

iconutil -c icns "$ICONSET" -o "$OUT_ICNS"
echo "Icône → $OUT_ICNS"