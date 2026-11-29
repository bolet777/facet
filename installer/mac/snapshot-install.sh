#!/usr/bin/env bash
# Photographie une installation Facet dans un dossier hors du clone git.
# Ne lit pas ~/.config/facet : --root est obligatoire.
# Ne remplace ni /Applications/Facet.app ni une bibliothèque existante.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage: bash installer/mac/snapshot-install.sh --root DIR --dest DIR [OPTIONS]

Écrit une sauvegarde cohérente de l'installation désignée par --root.
Le dossier --dest ne doit pas exister. Il n'est pas versionné.

Options:
  --root DIR     Dossier bibliothèque (install.env). Obligatoire.
  --dest DIR     Destination de la sauvegarde. Obligatoire, hors du clone.
  --code DIR     Clone à archiver. Défaut : FACET_CODE de cet install.env.
  --bundle APP   Copie ce .app. Ne remplace rien dans /Applications.
  --client-dist DIR
                 Copie ce client compilé. Défaut : <code>/client/dist s'il existe.

La base est copiée par l'API de sauvegarde SQLite, depuis une connexion neuve
(pas celle qui tient une transaction). Les commits du journal WAL sont inclus,
les transactions ouvertes non. Si la copie n'avance plus pendant
FACET_SNAPSHOT_STALL_SEC secondes (défaut 20), elle est abandonnée.
Un échec n'écrit pas --dest : le dossier n'existe qu'après publication,
avec le fichier COMPLETE. Le venv n'est pas copié. Les clés et la
configuration sont copiées en mode 0600 et ne sont pas affichées.
EOF
}

ROOT=""
DEST=""
CODE=""
BUNDLE=""
CLIENT_DIST=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT="${2:-}"; shift 2 ;;
    --dest) DEST="${2:-}"; shift 2 ;;
    --code) CODE="${2:-}"; shift 2 ;;
    --bundle) BUNDLE="${2:-}"; shift 2 ;;
    --client-dist) CLIENT_DIST="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "Sauvegarde refusée: $1" >&2; exit 1; }

[[ -n "$ROOT" && -n "$DEST" ]] || die "--root et --dest sont obligatoires"
[[ -f "$ROOT/install.env" ]] || die "install.env absent dans $ROOT"
[[ ! -e "$DEST" ]] || die "la destination existe déjà: $DEST"
[[ "$ROOT" != "$DEST" ]] || die "la destination ne peut pas être le dossier bibliothèque"

case "$DEST" in
  /Applications|/Applications/*|"$HOME/Applications"|"$HOME/Applications"/*)
    die "ne pas écrire la sauvegarde dans un dossier Applications"
    ;;
esac

read_install() {
  FACET_INSTALL_ROOT="$ROOT" bash -c '
    set -euo pipefail
    . "$1" >/dev/null
    printf "DB_PATH=%q\nFACET_CODE=%q\nFACET_CONFIG=%q\nFACET_PYTHON=%q\n" \
      "$DB_PATH" "$FACET_CODE" "$FACET_CONFIG" "$FACET_PYTHON"
  ' _ "$SCRIPT_DIR/facet-env.sh"
}
# shellcheck disable=SC2046
eval "$(read_install)"
[[ -n "${CODE:-}" ]] || CODE="$FACET_CODE"

physical() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
if git -C "$CODE" rev-parse --show-toplevel >/dev/null 2>&1; then
  code_top="$(git -C "$CODE" rev-parse --show-toplevel)"
  code_top="$(physical "$code_top")"
  dest_phys="$(physical "$(dirname "$DEST")")/$(basename "$DEST")"
  case "$dest_phys" in
    "$code_top"|"$code_top"/*) die "la destination est dans le clone" ;;
  esac
fi
case "$DEST" in
  "$ROOT"|"$ROOT"/*) die "la destination est dans la bibliothèque" ;;
esac

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/facet-snapshot.XXXXXX")"
INCOMING=""
cleanup() {
  local rc=$?
  [[ -n "${STAGE:-}" && -d "$STAGE" ]] && rm -rf "$STAGE"
  [[ -n "${INCOMING:-}" && -d "$INCOMING" ]] && rm -rf "$INCOMING"
  exit "$rc"
}
trap cleanup EXIT

umask 077
mkdir -p "$STAGE/git" "$STAGE/config" "$STAGE/versions" "$STAGE/database"

code_sha="absent"
code_branch="absent"
code_dirty="0"
code_archive="no"
if git -C "$CODE" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  code_sha="$(git -C "$CODE" rev-parse HEAD)"
  code_branch="$(git -C "$CODE" symbolic-ref --short -q HEAD || echo detached)"
  code_dirty="$(git -C "$CODE" status --porcelain | wc -l | tr -d ' ')"
  if git -C "$CODE" archive --format=tar -o "$STAGE/git/code.tar" HEAD; then
    code_archive="yes"
  fi
fi
printf '%s\n' "$code_sha" >"$STAGE/git/HEAD"
printf '%s\n' "$code_branch" >"$STAGE/git/branch"
printf '%s\n' "$code_dirty" >"$STAGE/git/dirty-count"

db_state="absent"
db_version=""
db_bytes="0"
if [[ -f "$DB_PATH" ]]; then
  python3 - "$DB_PATH" "$STAGE/database/library.db" "$STAGE/database/meta.txt" <<'PY'
import os, sqlite3, sys, time
src_path, dst_path, meta_path = sys.argv[1], sys.argv[2], sys.argv[3]
stall = float(os.environ.get("FACET_SNAPSHOT_STALL_SEC", "20"))
# A new connection. backup() on the connection that already holds the write
# transaction makes sqlite3_backup_step return SQLITE_LOCKED, and CPython
# retries that forever. A separate connection reads the committed pages.
src = sqlite3.connect(src_path, timeout=1)
dst = sqlite3.connect(dst_path)
last_remaining = None
last_change = time.monotonic()
error = None

def progress(status, remaining, total):
    global last_remaining, last_change
    del status, total
    if remaining != last_remaining:
        last_remaining = remaining
        last_change = time.monotonic()
    elif time.monotonic() - last_change >= stall:
        raise TimeoutError(
            "sqlite backup made no progress for %.0fs; nothing was published" % stall
        )

try:
    src.backup(dst, pages=64, progress=progress)
    version = src.execute("PRAGMA user_version").fetchone()[0]
    check = dst.execute("PRAGMA integrity_check").fetchone()[0]
    if check != "ok":
        raise RuntimeError("sqlite backup failed integrity_check")
except Exception as exc:
    error = exc
finally:
    dst.close()
    src.close()
if error is not None:
    try:
        os.remove(dst_path)
    except OSError:
        pass
    raise error
with open(meta_path, "w", encoding="utf-8") as fh:
    fh.write(f"method=sqlite-backup-api\nuser_version={version}\n")
PY
  db_state="sqlite-backup"
  db_bytes="$(wc -c <"$STAGE/database/library.db" | tr -d ' ')"
  db_version="$(awk -F= '$1=="user_version"{print $2}' "$STAGE/database/meta.txt")"
else
  printf '%s\n' "method=absent" >"$STAGE/database/meta.txt"
fi

cp "$ROOT/install.env" "$STAGE/config/install.env"
chmod 600 "$STAGE/config/install.env"
config_state="absent"
if [[ -f "$FACET_CONFIG" ]]; then
  cp "$FACET_CONFIG" "$STAGE/config/scoring_config.json"
  chmod 600 "$STAGE/config/scoring_config.json"
  config_state="present"
fi

key_state="absent"
key_file="$ROOT/data/access.key"
if [[ -f "$key_file" ]]; then
  mkdir -p "$STAGE/secrets"
  cp "$key_file" "$STAGE/secrets/access.key"
  chmod 600 "$STAGE/secrets/access.key"
  key_state="present"
fi

{
  printf 'python3 %s\n' "$(python3 --version 2>&1 || echo absent)"
  printf 'node %s\n' "$(node --version 2>/dev/null || echo absent)"
  printf 'npm %s\n' "$(npm --version 2>/dev/null || echo absent)"
  printf 'swiftc %s\n' "$(swiftc --version 2>/dev/null | head -1 || echo absent)"
  printf 'exiftool %s\n' "$(exiftool -ver 2>/dev/null || echo absent)"
} >"$STAGE/versions/tools.txt"

pip_state="no"
case "$FACET_PYTHON" in
  */venv/bin/python|*/venv/bin/python3)
    if [[ -x "$FACET_PYTHON" ]]; then
      "$FACET_PYTHON" -m pip freeze >"$STAGE/versions/pip-freeze.txt"
      pip_state="yes"
    fi
    ;;
esac
if [[ "$pip_state" == "no" ]]; then
  printf '%s\n' "venv non copié, pip freeze non produit (python hors venv du clone)" \
    >"$STAGE/versions/pip-freeze.txt"
fi

dist_state="absent"
dist_src="$CLIENT_DIST"
[[ -n "$dist_src" ]] || dist_src="$CODE/client/dist"
if [[ -d "$dist_src" ]]; then
  mkdir -p "$STAGE/client"
  cp -R "$dist_src" "$STAGE/client/dist"
  dist_state="copied"
fi

bundle_state="absent"
if [[ -n "$BUNDLE" ]]; then
  [[ -d "$BUNDLE" ]] || die "bundle introuvable: $BUNDLE"
  mkdir -p "$STAGE/bundle"
  ditto "$BUNDLE" "$STAGE/bundle/$(basename "$BUNDLE")"
  bundle_state="copied"
fi

cat >"$STAGE/MANIFEST.txt" <<EOF
format=1
source_root=$ROOT
source_code=$CODE
database=$db_state
database_user_version=${db_version:-unknown}
database_bytes=$db_bytes
access_key=$key_state
install_env=present
scoring_config=$config_state
code_sha=$code_sha
code_branch=$code_branch
code_dirty_count=$code_dirty
code_archive=$code_archive
client_dist=$dist_state
bundle=$bundle_state
venv=not-copied
pip_freeze=$pip_state
EOF

cat >"$STAGE/CLASSES.txt" <<EOF
Exactement dans cette sauvegarde
- l'arbre git commité ($code_sha) si code_archive=yes. Le travail non commité n'y est pas (code_dirty_count=$code_dirty).
- la base, si database=sqlite-backup : copie API SQLite, y compris les commits déjà dans le journal WAL, sans les transactions ouvertes.
- install.env, la configuration de notation et la clé d'accès quand ils sont marqués présents. Modes 0600. Non affichés.
- le client compilé si client_dist=copied.
- le bundle si bundle=copied.

À reconstruire
- le venv (pip freeze seulement quand le python du clone est son venv).
- le client compilé si client_dist=absent : (cd client && npm ci && npm run build) depuis la racine du code restauré.
- le bundle s'il n'a pas été copié : bash rebuild-deploy-mac.sh vers une destination explicite, après arrêt de l'instance concernée.

Non garanti
- ouvrir cette base avec un code plus ancien qu'une migration déjà appliquée au moment de la sauvegarde (user_version=${db_version:-unknown}). Une sauvegarde prise après la migration ne ramène pas l'ancien schéma.
- les écritures faites dans la base après cette sauvegarde.
- le travail non commité du clone.
- un bundle qui ne transmet pas FACET_ACCESS_KEY : le restaurer laisserait la protection inactive. restore-snapshot.sh le refuse.
EOF

printf '1\n' >"$STAGE/COMPLETE"
chmod 700 "$STAGE"
mkdir -p "$(dirname "$DEST")"
INCOMING="$(dirname "$DEST")/.facet-snapshot.incoming.$$"
if ! mv "$STAGE" "$INCOMING"; then
  rm -rf "$INCOMING"
  INCOMING=""
  die "publication interrompue, destination non créée"
fi
STAGE=""
if [[ ! -f "$INCOMING/COMPLETE" || ! -f "$INCOMING/MANIFEST.txt" || ! -f "$INCOMING/database/meta.txt" ]]; then
  rm -rf "$INCOMING"
  INCOMING=""
  die "sauvegarde incomplète, destination non créée"
fi
mv "$INCOMING" "$DEST"
INCOMING=""
trap - EXIT
chmod 700 "$DEST"
if [[ ! -f "$DEST/COMPLETE" ]]; then
  rm -rf "$DEST"
  die "sauvegarde incomplète, destination retirée"
fi
echo "Sauvegarde écrite (manifeste sans secret): $DEST"
