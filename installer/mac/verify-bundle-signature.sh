#!/usr/bin/env bash
# Bundle temporaire : signature ad hoc, icône, scripts, et le fait que
# l'attente du lanceur ne bloque pas le thread principal.
# Ne lance pas l'application installée, n'ouvre pas la bibliothèque réelle
# et ne modifie aucune autorisation macOS.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ROOT="$(mktemp -d /tmp/facet-bundle-signature.XXXXXX)"
APP="$ROOT/Facet.app"
cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT

case "$APP" in
  /Applications/*|"$HOME/Applications"/*)
    echo "destination refusée : $APP" >&2
    exit 2
    ;;
esac

PASS=0
FAIL=0
_assert() {
  local name="$1"
  shift
  if "$@"; then
    echo "OK   $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name" >&2
    FAIL=$((FAIL + 1))
  fi
}

echo "Build $APP"
bash "$SCRIPT_DIR/build-facet-app.sh" "$APP" >"$ROOT/build.log"

_assert "strict signature" codesign --verify --strict "$APP"
sig="$(codesign -dv "$APP" 2>&1)"
_assert "ad-hoc signature" grep -q '^Signature=adhoc$' <<<"$sig"
_assert "sealed resources" grep -q '^Sealed Resources' <<<"$sig"
_assert "bundle identifier" test "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" = "ca.bolet777.facet.viewer"
head="$(git -C "$REPO" rev-parse HEAD)"
_assert "embedded commit is HEAD" test "$(plutil -extract FacetBuildCommit raw "$APP/Contents/Info.plist")" = "$head"
_assert "icon present" test -s "$APP/Contents/Resources/Facet.icns"
for res in launch-facet.sh facet-env.sh facet-process.sh stop-facet.sh; do
  _assert "embedded $res" cmp -s "$SCRIPT_DIR/$res" "$APP/Contents/Resources/$res"
done
_assert "launcher executable" test -x "$APP/Contents/Resources/launch-facet.sh"

python3 - "$REPO/installer/mac/FacetApp.swift" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
start = text.index("func applicationDidFinishLaunching")
end = text.index("private func continueLaunch")
body = text[start:end]
if "uiMode = resolveUIMode()" in body:
    raise SystemExit("resolveUIMode is still called on the main-thread path")
if body.index("DispatchQueue.global") > body.index("resolveUIMode()"):
    raise SystemExit("resolveUIMode runs before the background queue")
if "showWaiting(\"Démarrage de Facet…\")" not in body:
    raise SystemExit("the waiting window is not shown before the launcher")
for message in (
    "Le serveur Facet s’est arrêté.",
    "Le serveur ne répond pas (délai dépassé ou processus arrêté).",
    "Clé d'accès locale illisible.",
    "URL Facet introuvable.",
):
    if message not in text:
        raise SystemExit(f"startup error no longer shown: {message}")
PY
echo "OK   launcher wait is off the main thread and startup errors stay visible"
PASS=$((PASS + 1))

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
