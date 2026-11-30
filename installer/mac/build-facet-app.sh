#!/usr/bin/env bash
# Construit le bundle WKWebView vers une destination EXPLICITE (normalement
# temporaire). Ce script ne déploie pas : il n'écrit jamais dans /Applications
# ni dans ~/Applications et ne crée aucun raccourci. L'installation passe par
# rebuild-deploy-mac.sh (racine du dépôt), qui construit ici en temporaire,
# vérifie le bundle, puis l'installe dans /Applications/Facet.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ $# -ne 1 || -z "${1:-}" ]]; then
  echo "Usage: bash installer/mac/build-facet-app.sh <destination-explicite/Facet.app>" >&2
  echo "  (normalement un emplacement temporaire ; pour installer : bash rebuild-deploy-mac.sh)" >&2
  exit 2
fi
DEST="$1"
case "$DEST" in
  /Applications/Facet.app|"$HOME/Applications/Facet.app")
    echo "Refus: $DEST est un emplacement d'installation, pas de construction." >&2
    echo "  Construisez vers un temporaire, ou installez via : bash rebuild-deploy-mac.sh" >&2
    exit 2
    ;;
esac
MACOS="$DEST/Contents/MacOS"
RES="$DEST/Contents/Resources"

# --- Métadonnées « À propos » générées au build (jamais codées en dur) ---
# Version Facet : source unique `pyproject.toml` (comme macos/build-app.sh).
# Commit : HEAD git courant, embarqué dans Info.plist pour rester lisible
# sur la machine cible sans le dépôt. Version de l'intégration macOS :
# propre à cette coquille WKWebView (anciennement CFBundleShortVersionString
# 0.1.0), distincte de la version Facet.
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
MAC_INTEGRATION_VERSION="0.1.0"
FACET_VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$REPO_ROOT/pyproject.toml" | head -1)"
if [[ -z "$FACET_VERSION" ]]; then
  echo "Version Facet introuvable dans $REPO_ROOT/pyproject.toml." >&2
  exit 1
fi
FACET_COMMIT="inconnu"
FACET_BUILD_TREE="inconnue"
if git -C "$REPO_ROOT" rev-parse --verify HEAD >/dev/null 2>&1; then
  FACET_COMMIT="$(git -C "$REPO_ROOT" rev-parse HEAD)"
  if [[ -n "$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null)" ]]; then
    FACET_BUILD_TREE="modifiée (changements non commités)"
  else
    FACET_BUILD_TREE="propre"
  fi
fi
FACET_BUILD_DATE="$(date -u +%Y-%m-%d)"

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

if command -v swiftc >/dev/null 2>&1; then
  SWIFT_SOURCES=(
    "$SCRIPT_DIR/FacetMain.swift"
    "$SCRIPT_DIR/FacetApp.swift"
    "$SCRIPT_DIR/FacetAbout.swift"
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

cat >"$DEST/Contents/Info.plist" <<EOF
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
  <string>${FACET_BUNDLE_ID:-ca.bolet777.facet.viewer}</string>
  <key>CFBundleName</key>
  <string>Facet</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$FACET_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$FACET_VERSION</string>
  <key>FacetVersion</key>
  <string>$FACET_VERSION</string>
  <key>FacetMacIntegrationVersion</key>
  <string>$MAC_INTEGRATION_VERSION</string>
  <key>FacetBuildCommit</key>
  <string>$FACET_COMMIT</string>
  <key>FacetBuildTree</key>
  <string>$FACET_BUILD_TREE</string>
  <key>FacetBuildDate</key>
  <string>$FACET_BUILD_DATE</string>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 Nicolas Coevoet — Licence MIT. Projet d’origine : https://github.com/ncoevoet/facet ; intégration macOS : https://github.com/bolet777/facet</string>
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

# swiftc only linker-signs the executable. Left that way, the bundle has no
# sealed signature, macOS treats it as unsigned, and a Dock launch blocks in
# open() on the library volume: the privacy prompt cannot finish. This ad-hoc
# signature identifies the bundle. A Developer ID signature still replaces it
# for distribution (DISTRIBUTION.md).
codesign --force --sign - "$DEST"
codesign --verify --strict "$DEST"

echo "Facet.app (build seulement, non installé) → $DEST"
echo "Métadonnées À propos : Facet $FACET_VERSION, intégration macOS $MAC_INTEGRATION_VERSION, commit $FACET_COMMIT (arborescence $FACET_BUILD_TREE, $FACET_BUILD_DATE)"
echo "Pour installer dans /Applications/Facet.app : bash rebuild-deploy-mac.sh"
