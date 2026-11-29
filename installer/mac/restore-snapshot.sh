#!/usr/bin/env bash
# Restaure une sauvegarde dans un dossier vide.
# Refuse un bundle qui n'active pas la protection d'accès actuelle.
# N'écrit jamais dans /Applications ni ~/Applications, et n'efface pas de clé.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  bash installer/mac/restore-snapshot.sh --check-bundle APP
  bash installer/mac/restore-snapshot.sh --snapshot DIR --root DIR --code DIR --bundle APP

--check-bundle quitte 0 si le bundle transmet FACET_ACCESS_KEY et ouvre /api/access,
3 sinon. Aucun fichier n'est écrit.

La restauration exige un dossier --root absent ou vide, un --code qui contient
api/access_key.py, et un --bundle protégé. Le bundle 60f79c22 ne l'est pas :
il ne transmet pas la clé, et le poser désactiverait la protection.
EOF
}

SNAP=""
ROOT=""
CODE=""
BUNDLE=""
CHECK_BUNDLE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --snapshot) SNAP="${2:-}"; shift 2 ;;
    --root) ROOT="${2:-}"; shift 2 ;;
    --code) CODE="${2:-}"; shift 2 ;;
    --bundle) BUNDLE="${2:-}"; shift 2 ;;
    --check-bundle) CHECK_BUNDLE="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

refuse() {
  local code="$1"
  shift
  echo "$*" >&2
  exit "$code"
}

bundle_is_protected() {
  local app="$1"
  local script="$app/Contents/Resources/launch-facet.sh"
  local bin="$app/Contents/MacOS/Facet"
  [[ -f "$script" ]] || return 3
  if ! grep -q 'FACET_ACCESS_KEY=' "$script"; then
    echo "Restauration refusée: ce bundle ne transmet pas FACET_ACCESS_KEY. La protection resterait inactive. Le bundle historique 60f79c22 est dans ce cas. Conservez un bundle dont le lanceur passe la clé au viewer." >&2
    return 3
  fi
  if grep -q '/api/access' "$script" || { [[ -f "$bin" ]] && grep -a -q -F '/api/access' "$bin"; }; then
    return 0
  fi
  echo "Restauration refusée: ce bundle définit FACET_ACCESS_KEY mais n'ouvre pas /api/access. La fenêtre n'obtiendrait pas le cookie. La protection n'est pas désactivée pour compenser." >&2
  return 3
}

if [[ -n "$CHECK_BUNDLE" ]]; then
  bundle_is_protected "$CHECK_BUNDLE"
  echo "Bundle protégé: la clé est transmise et /api/access est ouvert."
  exit 0
fi

[[ -n "$SNAP" && -n "$ROOT" && -n "$CODE" && -n "$BUNDLE" ]] \
  || refuse 2 "--snapshot, --root, --code et --bundle sont obligatoires"
[[ -f "$SNAP/COMPLETE" && -f "$SNAP/MANIFEST.txt" ]] \
  || refuse 2 "sauvegarde incomplète: publication non terminée. Rien n'a été écrit."
[[ -d "$CODE" ]] || refuse 2 "code introuvable"
[[ -f "$CODE/api/access_key.py" ]] \
  || refuse 4 "Restauration refusée: ce code n'a pas api/access_key.py. La route /api/access manquerait. Aucune clé n'est retirée et la protection n'est pas désactivée."

case "$ROOT" in
  /Applications|/Applications/*|"$HOME/Applications"|"$HOME/Applications"/*)
    refuse 2 "ce script n'écrit pas dans un dossier Applications"
    ;;
esac
case "$BUNDLE" in
  /Applications/Facet.app|"$HOME/Applications/Facet.app")
    refuse 2 "ce script ne remplace pas l'application installée"
    ;;
esac

bundle_is_protected "$BUNDLE" || exit $?

if [[ -e "$ROOT" ]]; then
  if [[ -n "$(find "$ROOT" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    refuse 1 "Restauration refusée: la destination n'est pas vide. Rien n'a été effacé."
  fi
fi

source_root="$(awk -F= '$1=="source_root"{print substr($0, index($0,"=")+1); exit}' "$SNAP/MANIFEST.txt")"
source_code="$(awk -F= '$1=="source_code"{print substr($0, index($0,"=")+1); exit}' "$SNAP/MANIFEST.txt")"

mkdir -p "$ROOT/config" "$ROOT/data" "$ROOT/logs"
python3 - "$SNAP/config/install.env" "$ROOT/install.env" "$source_root" "$ROOT" "$source_code" "$CODE" <<'PY'
import os, sys
src, dst, old_root, new_root, old_code, new_code = sys.argv[1:]
text = open(src, encoding="utf-8").read()
if old_root:
    text = text.replace(old_root, new_root)
if old_code and new_code:
    text = text.replace(old_code, new_code)
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, text.encode())
os.close(fd)
PY
chmod 600 "$ROOT/install.env"

if [[ -f "$SNAP/config/scoring_config.json" ]]; then
  cp "$SNAP/config/scoring_config.json" "$ROOT/config/scoring_config.json"
  chmod 600 "$ROOT/config/scoring_config.json"
fi
if [[ -f "$SNAP/secrets/access.key" ]]; then
  cp "$SNAP/secrets/access.key" "$ROOT/data/access.key"
  chmod 600 "$ROOT/data/access.key"
fi
if [[ -f "$SNAP/database/library.db" ]]; then
  cp "$SNAP/database/library.db" "$ROOT/data/library.db"
  chmod 600 "$ROOT/data/library.db"
fi
echo "Restauration écrite dans un dossier vide. La clé n'est pas affichée."
