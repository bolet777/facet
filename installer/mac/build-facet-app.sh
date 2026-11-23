#!/usr/bin/env bash
# Build ~/Applications/Facet.app from installer/mac (reversible: delete the .app).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:-$HOME/Applications/Facet.app}"
MACOS="$DEST/Contents/MacOS"
RES="$DEST/Contents/Resources"

if [[ ! -f "$SCRIPT_DIR/Facet.png" ]]; then
  echo "Facet.png manquant dans installer/mac (icône source)." >&2
  exit 1
fi
bash "$SCRIPT_DIR/build-facet-icons.sh"

rm -rf "$DEST"
mkdir -p "$MACOS" "$RES"

cp "$SCRIPT_DIR/launch-facet.sh" "$SCRIPT_DIR/facet-env.sh" "$SCRIPT_DIR/facet-process.sh" "$RES/"
chmod +x "$RES/launch-facet.sh"

cp "$SCRIPT_DIR/stop-facet.sh" "$RES/"
chmod +x "$RES/stop-facet.sh"

cat >"$HOME/Applications/Quit Facet.command" <<QEOF
#!/bin/zsh
APP_RES="$DEST/Contents/Resources"
if [[ -x "\$APP_RES/stop-facet.sh" ]]; then
  exec "\$APP_RES/stop-facet.sh"
fi
exec "$SCRIPT_DIR/stop-facet.sh"
QEOF
chmod +x "$HOME/Applications/Quit Facet.command"

if command -v swiftc >/dev/null 2>&1; then
  SWIFT_SOURCES=(
    "$SCRIPT_DIR/FacetMain.swift"
    "$SCRIPT_DIR/FacetApp.swift"
    "$SCRIPT_DIR/FacetWebViewController.swift"
    "$SCRIPT_DIR/FacetBatchDiag.swift"
    "$SCRIPT_DIR/FacetBatchDownload.swift"
  )
  SWIFT_FLAGS=(-O -g -o "$MACOS/Facet" "${SWIFT_SOURCES[@]}" -framework AppKit -framework WebKit)
  if [[ "${FACET_DIAG_BATCH:-}" == "1" ]]; then
    SWIFT_FLAGS=(-O -g -DFACET_BATCH_DIAG -o "$MACOS/Facet" "${SWIFT_SOURCES[@]}" -framework AppKit -framework WebKit)
    echo "Build lot diagnostic (FACET_BATCH_DIAG=1, symboles -g)"
  fi
  swiftc "${SWIFT_FLAGS[@]}"
  echo "Facet.app executable: Swift (WKWebView + lanceur)"
  if [[ -f "$MACOS/Facet" ]]; then
  dsymutil "$MACOS/Facet" -o "$DEST/Contents/Facet.dSYM" 2>/dev/null || true
  fi
else
  cat >"$MACOS/Facet" <<'EOF'
#!/bin/bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export FACET_APP_BUNDLE=1
exec "$ROOT/Resources/launch-facet.sh" app
EOF
  chmod +x "$MACOS/Facet"
  echo "Attention: swiftc absent — repli bash (Cmd+Q non garanti)." >&2
fi

cat >"$DEST/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>fr</string>
  <key>CFBundleExecutable</key>
  <string>Facet</string>
  <key>CFBundleIconFile</key>
  <string>Facet</string>
  <key>CFBundleIdentifier</key>
  <string>ca.bolet777.facet.viewer</string>
  <key>CFBundleName</key>
  <string>Facet</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>LSUIElement</key>
  <false/>
  <key>LSMultipleInstancesProhibited</key>
  <true/>
</dict>
</plist>
EOF

cp "$SCRIPT_DIR/Facet.icns" "$RES/Facet.icns"
cp "$SCRIPT_DIR/install.env.example" "$RES/install.env.example"
echo "Facet.app → $DEST"
echo "Configurez ~/.config/facet/install.env (FACET_INSTALL_ROOT) puis lancez l'app."