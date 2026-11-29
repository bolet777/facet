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

La base est écrite au chemin que le lanceur lit dans l'install.env restauré
(DB_PATH, sinon data/photo_scores.db), pas sous un nom imposé. Le script charge
cet install.env par facet-env.sh, comme le lanceur, et contrôle ce qu'il résout :
  - sous l'ancienne racine : le chemin suit la nouvelle racine ;
  - absolu hors de l'ancienne racine : la base (et FACET_CONFIG, FACET_LOG_DIR de
    même) est restaurée sous --root (data/<nom>, config/<nom>, logs) et install.env
    reçoit une ligne finale qui l'emporte (l'ancienne ligne reste au-dessus, la dernière
    gagne). Rien n'est jamais écrit à l'ancien chemin ;
  - relatif, ou nom qui écraserait data/access.key ou install.env, ou base et
    configuration au même chemin : refus (code 5), rien n'est écrit ;
  - FACET_CODE doit désigner --code.
Un échec en cours de route retire ce que le script a créé, et seulement cela.
Codes : 1 destination non vide, 2 usage ou sauvegarde incomplète, 3 bundle non
protégé, 4 code sans api/access_key.py, 5 chemins refusés.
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
[[ -f "$SNAP/config/install.env" ]] \
  || refuse 2 "sauvegarde incomplète: config/install.env absent. Rien n'a été écrit."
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

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source_root="$(awk -F= '$1=="source_root"{print substr($0, index($0,"=")+1); exit}' "$SNAP/MANIFEST.txt")"
source_code="$(awk -F= '$1=="source_code"{print substr($0, index($0,"=")+1); exit}' "$SNAP/MANIFEST.txt")"

# What this run created, so a failure removes exactly that and nothing a user put there.
CREATED=()
COMMITTED=0
undo() {
  local i p
  for ((i = ${#CREATED[@]} - 1; i >= 0; i--)); do
    p="${CREATED[i]}"
    if [[ -d "$p" && ! -L "$p" ]]; then rmdir "$p" 2>/dev/null || true; else rm -f "$p"; fi
  done
}
on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 && "$COMMITTED" -eq 0 ]]; then undo; fi
  exit "$rc"
}
trap on_exit EXIT

make_dir() { # DIR : mkdir -p that records each directory it creates, parents first
  local d="$1"
  [[ -d "$d" ]] && return 0
  make_dir "$(dirname "$d")"
  mkdir "$d"
  CREATED+=("$d")
}

# install.env resolved exactly as launch-facet.sh does (facet-env.sh), in a clean
# environment: FACET_INSTALL_ROOT, FACET_CODE, DB_PATH, FACET_CONFIG, FACET_LOG_DIR, one per line.
resolve_env() {
  env -i HOME="${HOME:-/}" PATH="$PATH" FACET_INSTALL_ROOT="$ROOT" bash -c '
    set -euo pipefail
    . "$1" >/dev/null
    printf "%s\n" "$FACET_INSTALL_ROOT" "$FACET_CODE" "$DB_PATH" "$FACET_CONFIG" "$FACET_LOG_DIR"
  ' _ "$SCRIPT_DIR/facet-env.sh"
}

# Decides, from what the launcher resolves, what install.env must pin.
# Prints OVERRIDE<TAB>VAR<TAB>VALUE<TAB>REASON lines, then DB / CONFIG / LOG targets.
# Returns 5 with the reason on stderr to refuse.
plan_paths() {
  local resolved
  resolved="$(resolve_env)" || {
    echo "Restauration refusée: l'install.env restauré n'est pas lisible par le lanceur. Rien n'a été écrit." >&2
    return 5
  }
  python3 - "$ROOT" "$CODE" "$resolved" <<'PY'
import os, sys

root, code, resolved = sys.argv[1:]
lines = resolved.split("\n")
if len(lines) != 5:
    print("Restauration refusée: chemins illisibles (retour à la ligne dans un chemin). Rien n'a été écrit.", file=sys.stderr)
    raise SystemExit(5)
r_root, r_code, r_db, r_cfg, r_log = lines
real = os.path.realpath
RESERVED = {"access.key", "facet-viewer.launch", "facet-start.lock.d", "install.env"}
out = []


def refuse(msg):
    print("Restauration refusée: " + msg + " Rien n'a été écrit.", file=sys.stderr)
    raise SystemExit(5)


def inside(path):
    base = real(root)
    resolved_path = real(path)
    return resolved_path != base and resolved_path.startswith(base + os.sep)


def relocate(var, value, subdir):
    if not os.path.isabs(value):
        refuse("%s est relatif (%s) : le lanceur le lirait depuis le répertoire courant. "
               "Donnez un chemin absolu dans install.env." % (var, value))
    if inside(value):
        return value
    why = ("%s=%s est hors de la bibliothèque d'origine : restauré sous la nouvelle racine, "
           "jamais à l'ancien chemin" % (var, value))
    if subdir == "logs":
        target = os.path.join(root, "logs")
    else:
        name = os.path.basename(value.rstrip("/"))
        if not name or name in (".", "..") or name in RESERVED:
            refuse("%s (%s) hors de la bibliothèque d'origine porterait un nom réservé (%s)." % (var, value, name))
        target = os.path.join(root, subdir, name)
    out.append((var, target, why))
    return target


if real(r_root) != real(root):
    out.append(("FACET_INSTALL_ROOT", root, "FACET_INSTALL_ROOT=%s ne désignait pas la nouvelle racine" % r_root))
if real(r_code) != real(code):
    out.append(("FACET_CODE", code, "FACET_CODE=%s remplacé par --code" % r_code))
db = relocate("DB_PATH", r_db, "data")
cfg = relocate("FACET_CONFIG", r_cfg, "config")
log = relocate("FACET_LOG_DIR", r_log, "logs")

reserved_paths = {real(os.path.join(root, "install.env")), real(os.path.join(root, "data", "access.key"))}
for var, path in (("DB_PATH", db), ("FACET_CONFIG", cfg)):
    if real(path) in reserved_paths:
        refuse("%s (%s) écraserait install.env ou data/access.key." % (var, path))
if real(db) == real(cfg):
    refuse("DB_PATH et FACET_CONFIG désignent le même fichier (%s)." % db)

for var, value, why in out:
    print("OVERRIDE\t%s\t%s\t%s" % (var, value, why))
print("DB\t%s" % db)
print("CONFIG\t%s" % cfg)
print("LOG\t%s" % log)
PY
}

make_dir "$ROOT"
INSTALL_ENV="$ROOT/install.env"
CREATED+=("$INSTALL_ENV")
python3 - "$SNAP/config/install.env" "$INSTALL_ENV" "$source_root" "$ROOT" "$source_code" "$CODE" <<'PY'
import os, re, sys

src, dst, old_root, new_root, old_code, new_code = sys.argv[1:]
with open(src, encoding="utf-8") as fh:
    text = fh.read()


def swap(text, old, new):
    # Whole path components only: /x/lib must not rewrite the head of /x/lib2.
    if not old:
        return text
    return re.sub(re.escape(old) + r"(?=[/\"'\s]|$)", lambda _: new, text, flags=re.M)


text = swap(text, old_root, new_root)
text = swap(text, old_code, new_code)
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, text.encode())
os.close(fd)
PY
chmod 600 "$INSTALL_ENV"

PLAN="$(plan_paths)" || exit "$?"
OVERRIDES="$(grep '^OVERRIDE' <<<"$PLAN" || true)"
if [[ -n "$OVERRIDES" ]]; then
  printf '\n# restore-snapshot.sh: chemins ramenés sous cette racine\n' >>"$INSTALL_ENV"
  while IFS=$'\t' read -r _ var value why; do
    printf '%s=%q\n' "$var" "$value" >>"$INSTALL_ENV"
    echo "Restauration : $why -> $value"
  done <<<"$OVERRIDES"
fi
# The same resolution again, through the launcher's own loader: it must now be exact.
PLAN="$(plan_paths)" || exit "$?"
if grep -q '^OVERRIDE' <<<"$PLAN"; then
  refuse 5 "Restauration refusée: install.env ne se résout toujours pas sous la nouvelle racine. Rien n'a été écrit."
fi
DB_TARGET="$(awk -F'\t' '$1=="DB"{print $2}' <<<"$PLAN")"
CONFIG_TARGET="$(awk -F'\t' '$1=="CONFIG"{print $2}' <<<"$PLAN")"
LOG_TARGET="$(awk -F'\t' '$1=="LOG"{print $2}' <<<"$PLAN")"

put() { # SRC DEST MODE : copy beside the target, then rename, so no half file is ever at DEST
  local from="$1" to="$2" mode="$3" tmp
  make_dir "$(dirname "$to")"
  [[ ! -e "$to" ]] || refuse 5 "Restauration refusée: $to existe déjà. Rien n'a été effacé."
  tmp="$to.restore-tmp.$$"
  CREATED+=("$tmp")
  cp "$from" "$tmp"
  chmod "$mode" "$tmp"
  mv "$tmp" "$to"
  CREATED+=("$to")
}

make_dir "$LOG_TARGET"
if [[ -f "$SNAP/config/scoring_config.json" ]]; then
  put "$SNAP/config/scoring_config.json" "$CONFIG_TARGET" 600
fi
if [[ -f "$SNAP/secrets/access.key" ]]; then
  put "$SNAP/secrets/access.key" "$ROOT/data/access.key" 600
fi
if [[ -f "$SNAP/database/library.db" ]]; then
  put "$SNAP/database/library.db" "$DB_TARGET" 600
  echo "Base restaurée : $DB_TARGET"
else
  echo "La sauvegarde ne contient pas de base : aucune base n'est restaurée (DB_PATH=$DB_TARGET)."
fi
COMMITTED=1
echo "Restauration écrite dans un dossier vide. La clé n'est pas affichée."
