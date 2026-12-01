#!/usr/bin/env bash
# Met à jour le clone servi (fork, branche master) avec upstream/master, puis
# réinstalle /Applications/Facet.app. N'appelle aucun git push, ne remplace pas
# master par upstream/master, et ne lance pas database.py.
#
# Les étapes sont celles des scripts déjà en place :
#   snapshot-install.sh, prepare-update.sh, switch-update.sh (--hold / --release),
#   rebuild-deploy-mac.sh. Ce fichier ne réécrit pas leur logique.
#
# Depuis n'importe quel dossier :
#   bash update-facet-mac.sh
#   bash update-facet-mac.sh --continue | --abort | --resume | --rollback
#   bash update-facet-mac.sh --acknowledge-migration
#
# Variables de test (même rôle que FACET_UPDATE_FAILPOINT) :
#   FACET_ORCH_FAILPOINT   after-resolve | after-snapshot | after-prepare
#                          | before-switch | after-switch | after-deploy
#   FACET_ORCH_CRASH=1     le failpoint tue le processus (pas de piège EXIT)
#   FACET_ORCH_BLOCK_FILE  le failpoint attend la disparition de ce fichier
#   FACET_ORCH_REBUILD_CMD exécutable à la place de rebuild-deploy-mac.sh
#   FACET_ORCH_WORKTREE    worktree (défaut ~/.local/share/facet/update-worktree)
#   FACET_ORCH_SNAPSHOT_DEST  dossier de sauvegarde, qui ne doit pas exister
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SELF="$REPO/$(basename "${BASH_SOURCE[0]}")"
MAC="$REPO/installer/mac"

MODE="run"
ACK_FLAG=0
CODE_ARG=""
ROOT_ARG=""
BUNDLE_ARG=""
CODE=""
ROOT=""
BUNDLE="/Applications/Facet.app"
PORT=""
HOST=""
DB_PATH_RESOLVED=""
PY_RESOLVED=""
GIT_DIR=""
STATE=""
LOCKDIR=""
WORK=""
SNAP=""
PHASE=""
BEFORE=""
UPSTREAM=""
AFTER=""
DEPS=0
SCHEMA=0
ACK=0
PREVIOUS=""
PREPARE_NOTE="non lancée"
CLIENT_NOTE="non demandé"
PREBUILD_NOTE="non demandée"
DEPLOY_NOTE="non lancé"
SERVER_NOTE="non lancé"
OLD_VER=""
NEW_VER=""

usage() {
  cat <<EOF
Usage: bash update-facet-mac.sh [OPTIONS]

Intègre upstream/master dans le fork (branche master) et réinstalle Facet.app.
La configuration est lue comme par le lanceur (~/.config/facet/install.env,
puis la bibliothèque). FACET_CODE et FACET_INSTALL_ROOT n'ont pas besoin d'être
exportés. Aucun push. Aucune migration de base. Aucun déploiement dans ~/Applications.

Options:
  --code DIR     Clone à mettre à jour. Défaut : ce dépôt, qui doit être le
                 FACET_CODE de la configuration.
  --root DIR     Bibliothèque. Défaut : celle résolue par facet-env.sh.
  --bundle APP   Bundle à remplacer. Défaut : /Applications/Facet.app.
  --continue     Reprend une fusion en conflit déjà préparée.
  --abort        Abandonne la préparation et efface son worktree.
  --resume       Reprend une mise à jour interrompue après la préparation.
  --rollback     Annule une bascule tenue (code et client). Ne relance pas.
  --acknowledge-migration
                 Décision explicite : le schéma a changé, continuer sans
                 lancer database.py ni démarrer Facet.
  -h, --help     Affiche cette aide.

Codes : 0 fait (ou rien à intégrer), 1 refus ou échec, 2 modifications locales,
3 conflit, 4 migration à décider avant la bascule.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --code) CODE_ARG="${2:-}"; shift 2 ;;
    --root) ROOT_ARG="${2:-}"; shift 2 ;;
    --bundle) BUNDLE_ARG="${2:-}"; shift 2 ;;
    --continue) MODE="continue"; shift ;;
    --abort) MODE="abort"; shift ;;
    --resume) MODE="resume"; shift ;;
    --rollback) MODE="rollback"; shift ;;
    --acknowledge-migration) ACK_FLAG=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "Mise à jour refusée: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$1"; }
info() { printf '    %s\n' "$1"; }

physical() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }

on_exit() {
  local rc=$?
  if [[ -n "${LOCKDIR:-}" && -d "$LOCKDIR" && -f "$LOCKDIR/owner.pid" ]]; then
    local owner
    owner="$(tr -d '[:space:]' <"$LOCKDIR/owner.pid")"
    if [[ "$owner" == "$$" ]]; then
      rm -rf "$LOCKDIR"
    fi
  fi
  exit "$rc"
}
trap on_exit EXIT

orch_failpoint() {
  local name="$1"
  [[ "${FACET_ORCH_FAILPOINT:-}" == "$name" ]] || return 0
  if [[ "$name" == "after-resolve" ]]; then
    echo "Résolu : root=$ROOT code=$CODE"
  fi
  if [[ -n "${FACET_ORCH_BLOCK_FILE:-}" ]]; then
    echo "En attente ($name)." >&2
    while [[ -e "$FACET_ORCH_BLOCK_FILE" ]]; do
      sleep 0.05
    done
  fi
  if [[ -n "${FACET_ORCH_CRASH:-}" ]]; then
    kill -KILL $$
  fi
  echo "Interruption simulée ($name)." >&2
  exit 1
}

version_at() {
  local sha="$1" found
  found="$(git -C "$CODE" show "$sha:pyproject.toml" 2>/dev/null | sed -n 's/^version = "\(.*\)"/\1/p' | head -1 || true)"
  if [[ -n "$found" ]]; then
    printf '%s' "$found"
  else
    printf 'inconnue'
  fi
}

quoted_cmd() {
  printf 'bash %q --code %q --root %q --bundle %q' "$SELF" "$CODE" "$ROOT" "$BUNDLE"
  [[ $# -gt 0 ]] && printf ' %s' "$*"
  printf '\n'
}

refuse_user_applications() {
  local path="$1" parent base phys
  case "$path" in
    "$HOME/Applications"|"$HOME/Applications"/*)
      die "aucun déploiement dans ~/Applications ($path)"
      ;;
  esac
  parent="$(dirname "$path")"
  base="$(basename "$path")"
  if [[ -d "$parent" ]]; then
    phys="$(cd "$parent" && pwd -P)/$base"
  else
    phys="$path"
  fi
  case "$phys" in
    /Users/*/Applications|/Users/*/Applications/*)
      die "aucun déploiement dans ~/Applications ($phys)"
      ;;
  esac
}

# --- configuration -----------------------------------------------------------

resolve_config() {
  local exported_root="${FACET_INSTALL_ROOT:-}" exported_code="${FACET_CODE:-}"
  local cfg="$HOME/.config/facet/install.env" declared="" sub rc
  if [[ -z "$ROOT_ARG" && -n "$exported_root" && -f "$cfg" ]]; then
    declared="$(grep -E '^FACET_INSTALL_ROOT=' "$cfg" | tail -1 | sed -E 's/^FACET_INSTALL_ROOT=//; s/^["'\'']//; s/["'\'']$//' || true)"
    if [[ -n "$declared" ]]; then
      local left right
      left="$(physical "$exported_root")"
      right="$(physical "$declared")"
      [[ "$left" == "$right" ]] || die "FACET_INSTALL_ROOT exporté ($exported_root) et ~/.config/facet/install.env ($declared) ne désignent pas la même bibliothèque. Rien n'a été modifié."
    fi
  fi
  set +e
  sub="$(
    if [[ -n "$ROOT_ARG" ]]; then
      export FACET_INSTALL_ROOT="$ROOT_ARG"
    fi
    unset FACET_CODE || true
    # shellcheck disable=SC1091
    . "$MAC/facet-env.sh" >/dev/null
    printf 'ROOT=%q\nCODE=%q\nPORT=%q\nHOST=%q\nDB_PATH_RESOLVED=%q\nPY_RESOLVED=%q\n' \
      "$FACET_INSTALL_ROOT" "$FACET_CODE" "$FACET_PORT" "$FACET_HOST" "$DB_PATH" "$FACET_PYTHON"
  )"
  rc=$?
  set -e
  [[ "$rc" -eq 0 ]] || die "configuration illisible. Rien n'a été modifié."
  eval "$sub"
  ROOT="$(physical "$ROOT")"
  CODE="$(physical "$CODE")"
  if [[ -n "$exported_code" && "$(physical "$exported_code")" != "$CODE" ]]; then
    die "FACET_CODE exporté ($exported_code) ne correspond pas à install.env ($CODE). Rien n'a été modifié."
  fi
  if [[ -n "$CODE_ARG" ]]; then
    CODE_ARG="$(physical "$CODE_ARG")"
    [[ "$CODE_ARG" == "$CODE" ]] || die "FACET_CODE configuré ($CODE) n'est pas --code ($CODE_ARG). Rien n'a été modifié."
    CODE="$CODE_ARG"
  elif [[ "$CODE" != "$REPO" ]]; then
    die "le code configuré est $CODE mais cette commande est dans $REPO. Rien n'a été modifié."
  fi
  if [[ -n "$BUNDLE_ARG" ]]; then
    BUNDLE="$BUNDLE_ARG"
  fi
  case "$BUNDLE" in
    "~") BUNDLE="$HOME" ;;
    "~/"*) BUNDLE="$HOME/${BUNDLE#\~/}" ;;
  esac
  case "$BUNDLE" in
    /*) ;;
    *) BUNDLE="$PWD/$BUNDLE" ;;
  esac
  BUNDLE="${BUNDLE%/}"
  refuse_user_applications "$BUNDLE"
  [[ "$BUNDLE" == *.app ]] || die "le bundle doit être un .app : $BUNDLE"
  case "$(physical "$(dirname "$BUNDLE")")/$(basename "$BUNDLE")" in
    "$CODE"|"$CODE"/*|"$ROOT"|"$ROOT"/*)
      die "le bundle ne peut pas être dans le clone ni dans la bibliothèque"
      ;;
  esac
}

load_git() {
  git -C "$CODE" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "pas un dépôt git: $CODE"
  GIT_DIR="$(git -C "$CODE" rev-parse --absolute-git-dir)"
  STATE="$GIT_DIR/facet-orch/state"
  WORK="${FACET_ORCH_WORKTREE:-$HOME/.local/share/facet/update-worktree}"
}

state_field() {
  [[ -f "$STATE" ]] || return 1
  awk -F= -v k="$1" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$STATE"
}

write_state() {
  mkdir -p "$(dirname "$STATE")"
  chmod 700 "$(dirname "$STATE")"
  local tmp="$STATE.tmp" old_umask
  old_umask="$(umask)"
  umask 077
  cat >"$tmp" <<EOF
phase=$PHASE
before=$BEFORE
upstream=$UPSTREAM
after=$AFTER
snapshot=$SNAP
worktree=$WORK
bundle=$BUNDLE
root=$ROOT
code=$CODE
deps=$DEPS
schema=$SCHEMA
ack=$ACK
previous=$PREVIOUS
EOF
  umask "$old_umask"
  mv "$tmp" "$STATE"
}

read_state() {
  [[ -f "$STATE" ]] || return 1
  PHASE="$(state_field phase || true)"
  BEFORE="$(state_field before || true)"
  UPSTREAM="$(state_field upstream || true)"
  AFTER="$(state_field after || true)"
  SNAP="$(state_field snapshot || true)"
  local stored_work stored_bundle stored_root stored_code
  stored_work="$(state_field worktree || true)"
  stored_bundle="$(state_field bundle || true)"
  stored_root="$(state_field root || true)"
  stored_code="$(state_field code || true)"
  DEPS="$(state_field deps || true)"
  SCHEMA="$(state_field schema || true)"
  ACK="$(state_field ack || true)"
  PREVIOUS="$(state_field previous || true)"
  [[ -n "$stored_work" ]] && WORK="$stored_work"
  if [[ -n "$stored_code" && "$(physical "$stored_code")" != "$(physical "$CODE")" ]]; then
    die "l'état de reprise vise ${stored_code}, pas le code résolu ${CODE}"
  fi
  if [[ -n "$stored_root" && "$(physical "$stored_root")" != "$(physical "$ROOT")" ]]; then
    die "l'état de reprise vise ${stored_root}, pas la bibliothèque résolue ${ROOT}"
  fi
  if [[ -n "$stored_bundle" && "$(physical "$stored_bundle")" != "$(physical "$BUNDLE")" ]]; then
    die "l'état de reprise vise ${stored_bundle}. Reprenez avec le même --bundle."
  fi
  DEPS="${DEPS:-0}"
  SCHEMA="${SCHEMA:-0}"
  ACK="${ACK:-0}"
  [[ "$ACK_FLAG" -eq 1 ]] && ACK=1
  refuse_user_applications "$BUNDLE"
  return 0
}

acquire_lock() {
  local i owner
  LOCKDIR="$GIT_DIR/facet-orch.lock.d"
  for i in 1 2 3; do
    if mkdir "$LOCKDIR" 2>/dev/null; then
      printf '%s\n' "$$" >"$LOCKDIR/owner.pid"
      return 0
    fi
    owner=""
    [[ -f "$LOCKDIR/owner.pid" ]] && owner="$(tr -d '[:space:]' <"$LOCKDIR/owner.pid")"
    if [[ -n "$owner" ]] && kill -0 "$owner" 2>/dev/null; then
      echo "Une mise à jour est déjà en cours (pid $owner)." >&2
      exit 1
    fi
    rm -rf "$LOCKDIR" 2>/dev/null || true
  done
  echo "Une mise à jour est déjà en cours." >&2
  exit 1
}

journal_path() {
  [[ -f "$GIT_DIR/facet-update/journal" ]] && printf '%s' "$GIT_DIR/facet-update/journal"
}

preflight() {
  [[ "$(uname -s)" == "Darwin" ]] || die "cette commande est réservée à macOS"
  command -v git >/dev/null 2>&1 || die "git est introuvable"
  command -v python3 >/dev/null 2>&1 || die "python3 est introuvable"
  command -v curl >/dev/null 2>&1 || die "curl est introuvable"
  local branch
  branch="$(git -C "$CODE" symbolic-ref --short -q HEAD || true)"
  [[ "$branch" == "master" ]] || die "la branche courante est '${branch:-détachée}', pas master. Rien n'a été modifié."
  git -C "$CODE" remote get-url origin >/dev/null 2>&1 || die "remote absent: origin"
  git -C "$CODE" remote get-url upstream >/dev/null 2>&1 || die "remote absent: upstream"
  if [[ "$MODE" == "run" || "$MODE" == "continue" ]]; then
    if [[ -n "$(git -C "$CODE" status --porcelain)" ]]; then
      echo "Modifications locales: aucune extraction, aucune fusion, aucun arrêt." >&2
      exit 2
    fi
  fi
  local user_app="$HOME/Applications/Facet.app"
  if [[ "$(physical "$(dirname "$BUNDLE")")/$(basename "$BUNDLE")" == "/Applications/Facet.app" && -e "$user_app" ]]; then
    die "Facet.app existe aussi dans ~/Applications. Cette commande n'y déploie pas et ne retire rien. Levez l'ambiguïté (installer/mac/README.md) puis relancez. Rien n'a été modifié."
  fi
  [[ -f "$ROOT/install.env" ]] || die "install.env absent dans $ROOT"
}

route_existing() {
  [[ "$MODE" == "run" ]] || return 0
  local journal=""
  journal="$(journal_path || true)"
  if [[ -n "$journal" ]]; then
    echo "Une bascule est inachevée. Facet ne doit pas être relancé tant qu'elle n'est pas terminée ou annulée." >&2
    echo "  Reprendre : $(quoted_cmd --resume)" >&2
    echo "  Annuler   : $(quoted_cmd --rollback)" >&2
    exit 1
  fi
  [[ -f "$STATE" ]] || return 0
  read_state || return 0
  if [[ "$ACK_FLAG" -eq 1 && "$SCHEMA" -eq 1 && "$PHASE" == "prepared" ]]; then
    MODE="resume"
    return 0
  fi
  case "$PHASE" in
    conflict)
      echo "Une fusion est en conflit dans $WORK. Le clone servi n'a pas changé." >&2
      echo "  Reprendre : $(quoted_cmd --continue)" >&2
      echo "  Abandonner: $(quoted_cmd --abort)" >&2
      exit 3
      ;;
    prepared)
      if [[ "$SCHEMA" -eq 1 ]]; then
        explain_schema
        exit 4
      fi
      echo "Une préparation est déjà en cours ($WORK)." >&2
      echo "  Reprendre : $(quoted_cmd --resume)" >&2
      echo "  Abandonner: $(quoted_cmd --abort)" >&2
      exit 1
      ;;
    snapshot)
      echo "Une sauvegarde a été prise et la préparation n'est pas terminée." >&2
      echo "  Reprendre : $(quoted_cmd --resume)" >&2
      echo "  Abandonner: $(quoted_cmd --abort)" >&2
      exit 1
      ;;
    held|deployed)
      if [[ "$SCHEMA" -eq 1 && "$PHASE" == "deployed" ]]; then
        echo "La bascule est faite et Facet n'a pas été relancé : le démarrage migrerait la base." >&2
        echo "  Annuler avant tout démarrage : $(quoted_cmd --rollback)" >&2
        printf '  Après votre propre migration : bash %q --code %q --root %q --release\n' \
          "$MAC/switch-update.sh" "$CODE" "$ROOT" >&2
        exit 1
      fi
      echo "Une bascule est inachevée (phase $PHASE)." >&2
      echo "  Reprendre : $(quoted_cmd --resume)" >&2
      echo "  Annuler   : $(quoted_cmd --rollback)" >&2
      exit 1
      ;;
  esac
}

# --- steps -------------------------------------------------------------------

fetch_upstream() {
  step "Récupération de upstream/master"
  local head_now
  head_now="$(git -C "$CODE" rev-parse HEAD)"
  GIT_TERMINAL_PROMPT=0 git -C "$CODE" fetch upstream master
  [[ "$(git -C "$CODE" rev-parse HEAD)" == "$head_now" ]] || die "la récupération a déplacé HEAD"
  UPSTREAM="$(git -C "$CODE" rev-parse upstream/master)"
  BEFORE="$head_now"
  if git -C "$CODE" merge-base --is-ancestor "$UPSTREAM" "$BEFORE"; then
    OLD_VER="$(version_at "$BEFORE")"
    echo "Rien à intégrer : ${UPSTREAM:0:12} est déjà dans master (${BEFORE:0:12}, version $OLD_VER)."
    echo "Facet n'a pas été arrêté. Aucune sauvegarde, aucune fusion, aucun push."
    exit 0
  fi
  info "upstream/master ${UPSTREAM:0:12} n'est pas encore dans ${BEFORE:0:12}"
}

snapshot_and_check() {
  step "Sauvegarde"
  if [[ -z "$SNAP" ]]; then
    if [[ -n "${FACET_ORCH_SNAPSHOT_DEST:-}" ]]; then
      SNAP="$FACET_ORCH_SNAPSHOT_DEST"
    else
      SNAP="$HOME/.local/share/facet/snapshots/$(date +%Y%m%d%H%M%S)"
    fi
  fi
  local -a bundle_args=()
  if [[ -d "$BUNDLE" ]]; then
    bundle_args=(--bundle "$BUNDLE")
  fi
  bash "$MAC/snapshot-install.sh" --root "$ROOT" --dest "$SNAP" --code "$CODE" "${bundle_args[@]+"${bundle_args[@]}"}"
  [[ -f "$SNAP/COMPLETE" && -f "$SNAP/MANIFEST.txt" ]] || die "sauvegarde incomplète: $SNAP"
  local sha bundled=""
  sha="$(awk -F= '$1=="code_sha"{print substr($0,index($0,"=")+1); exit}' "$SNAP/MANIFEST.txt")"
  [[ "$sha" == "$BEFORE" ]] || die "la sauvegarde n'a pas le commit servi ($sha)"
  if [[ -d "$BUNDLE" ]]; then
    bundled="$(awk -F= '$1=="bundle"{print substr($0,index($0,"=")+1); exit}' "$SNAP/MANIFEST.txt")"
    [[ "$bundled" == "copied" ]] || die "le bundle n'est pas dans la sauvegarde"
  fi
  if [[ -f "$SNAP/database/library.db" ]]; then
    python3 - "$SNAP/database/library.db" <<'PY' || die "la copie de la base ne passe pas integrity_check"
import sqlite3, sys
from urllib.parse import quote
con = sqlite3.connect("file:%s?mode=ro" % quote(sys.argv[1]), uri=True)
try:
    row = con.execute("PRAGMA integrity_check").fetchone()
    raise SystemExit(0 if row and row[0] == "ok" else 1)
finally:
    con.close()
PY
  fi
  info "Sauvegarde contrôlée (sans secret) : $SNAP"
  PHASE="snapshot"
  write_state
  orch_failpoint after-snapshot
}

prepare_merge() {
  step "Préparation de la fusion dans un worktree"
  if [[ -d "$WORK" && -f "$WORK.ready" ]]; then
    local sha ready_code
    sha="$(awk -F= '$1=="sha"{print substr($0,index($0,"=")+1); exit}' "$WORK.ready")"
    ready_code="$(awk -F= '$1=="code"{print substr($0,index($0,"=")+1); exit}' "$WORK.ready")"
    if [[ "$ready_code" == "$CODE" && "$(git -C "$WORK" rev-parse HEAD)" == "$sha" ]] \
      && git -C "$CODE" merge-base --is-ancestor "$BEFORE" "$sha" \
      && git -C "$CODE" merge-base --is-ancestor "$UPSTREAM" "$sha"; then
      AFTER="$sha"
      PREPARE_NOTE="préparation déjà prête, réutilisée"
      info "Préparation réutilisée : $WORK ($AFTER)"
      return 0
    fi
  fi
  if [[ -e "$WORK" || -e "$WORK.pending" ]]; then
    die "une préparation existe déjà dans $WORK. Reprenez avec --continue ou abandonnez avec --abort"
  fi
  local log rc=0
  log="$(mktemp)"
  FACET_GATE_PYTHON="$PY_RESOLVED" \
    bash "$MAC/prepare-update.sh" --code "$CODE" --dest "$WORK" --remote upstream --branch master >"$log" 2>&1 || rc=$?
  cat "$log"
  rm -f "$log"
  if [[ "$rc" -eq 3 ]]; then
    PHASE="conflict"
    write_state
    echo "Conflit conservé dans $WORK. Le clone servi n'a pas changé et Facet n'a pas été arrêté." >&2
    echo "  Résolvez les fichiers, git add, puis : $(quoted_cmd --continue)" >&2
    echo "  Abandonner : $(quoted_cmd --abort)" >&2
    exit 3
  fi
  if [[ "$rc" -eq 2 ]]; then
    exit 2
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "La préparation a échoué. Sauvegarde : $SNAP. Facet n'a pas été arrêté." >&2
    echo "  Réessayer : $(quoted_cmd --resume)" >&2
    echo "  Abandonner : $(quoted_cmd --abort)" >&2
    exit 1
  fi
  if [[ ! -d "$WORK" ]]; then
    rm -f "$STATE"
    exit 0
  fi
  AFTER="$(git -C "$WORK" rev-parse HEAD)"
  PREPARE_NOTE="fusion et vérification isolée"
  if git -C "$CODE" diff --name-only "$BEFORE" "$AFTER" | grep -qE '^(client/|i18n/)'; then
    CLIENT_NOTE="client construit dans le worktree"
  else
    CLIENT_NOTE="client inchangé, pas de construction"
  fi
  PHASE="prepared"
  write_state
  orch_failpoint after-prepare
}

explain_schema() {
  local old new
  old="$(git -C "$CODE" show "$BEFORE:db/schema.py" 2>/dev/null | sed -n 's/^SCHEMA_VERSION *= *//p' | head -1 || true)"
  new="$(git -C "$CODE" show "$AFTER:db/schema.py" 2>/dev/null | sed -n 's/^SCHEMA_VERSION *= *//p' | head -1 || true)"
  echo "Le schéma a changé (db/schema.py). SCHEMA_VERSION ${old:-absente} → ${new:-absente}." >&2
  git -C "$CODE" diff --stat "$BEFORE" "$AFTER" -- db/schema.py >&2 || true
  echo "Aucune migration n'a été lancée. La bascule n'a pas eu lieu. Facet n'a pas été arrêté." >&2
  echo "Démarrer le nouveau code exécute init_database. Cette commande ne le fera pas." >&2
  echo "Pour continuer sans migration automatique : $(quoted_cmd --acknowledge-migration)" >&2
  echo "Pour abandonner la préparation : $(quoted_cmd --abort)" >&2
  echo "Après la bascule, et seulement alors : $PY_RESOLVED $CODE/database.py --db $DB_PATH_RESOLVED" >&2
}

note_changes() {
  DEPS=0
  SCHEMA=0
  if ! git -C "$CODE" diff --quiet "$BEFORE" "$AFTER" -- \
    requirements.txt requirements.lock.txt requirements.legacy.lock.txt \
    requirements.restricted.txt requirements.restricted.lock.txt \
    requirements.legacy.restricted.lock.txt pyproject.toml \
    macos/requirements.in macos/requirements.lock.txt; then
    DEPS=1
  fi
  if ! git -C "$CODE" diff --quiet "$BEFORE" "$AFTER" -- db/schema.py; then
    SCHEMA=1
  fi
  ACK=$ACK_FLAG
  [[ "$(state_field ack 2>/dev/null || true)" == "1" ]] && ACK=1
  OLD_VER="$(version_at "$BEFORE")"
  NEW_VER="$(version_at "$AFTER")"
  if git -C "$CODE" diff --name-only "$BEFORE" "$AFTER" | grep -qE '^(client/|i18n/)'; then
    CLIENT_NOTE="client construit dans le worktree"
  else
    CLIENT_NOTE="client inchangé, pas de construction"
  fi
  if [[ "$SCHEMA" -eq 1 && "$ACK" -ne 1 ]]; then
    PHASE="prepared"
    write_state
    explain_schema
    exit 4
  fi
  PHASE="prepared"
  write_state
}

prebuild_bundle() {
  if [[ -n "${FACET_ORCH_REBUILD_CMD:-}" ]]; then
    PREBUILD_NOTE="construction du bundle reportée au remplaçant de test"
    return 0
  fi
  if [[ ! -x "$WORK/installer/mac/build-facet-app.sh" ]]; then
    PREBUILD_NOTE="pas de build-facet-app.sh dans le résultat, construction à l'installation"
    return 0
  fi
  command -v swiftc >/dev/null 2>&1 || die "swiftc est introuvable. Facet n'a pas été arrêté."
  step "Construction du bundle hors de l'installation"
  local stage
  stage="$(mktemp -d "${TMPDIR:-/tmp}/facet-orch-app.XXXXXX")"
  if bash "$WORK/installer/mac/build-facet-app.sh" "$stage/Facet.app"; then
    PREBUILD_NOTE="bundle compilé dans un temporaire avant la bascule"
    rm -rf "$stage"
  else
    rm -rf "$stage"
    echo "La construction du bundle a échoué. Facet n'a pas été arrêté. La préparation est dans $WORK." >&2
    echo "  Reprendre après correction : $(quoted_cmd --resume)" >&2
    echo "  Abandonner : $(quoted_cmd --abort)" >&2
    exit 1
  fi
}

quit_target_app() {
  [[ -d "$BUNDLE" ]] || return 0
  local pid args exe app pids="" alive
  pids=""
  for pid in $(pgrep -f 'Facet\.app/Contents/MacOS/Facet' 2>/dev/null || true); do
    args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    exe="${args%% *}"
    case "$exe" in
      */Contents/MacOS/Facet) app="${exe%/Contents/MacOS/Facet}" ;;
      *) continue ;;
    esac
    [[ "$(physical "$app")" == "$(physical "$BUNDLE")" ]] || continue
    pids="$pids $pid"
    if command -v osascript >/dev/null 2>&1; then
      osascript -e "tell application \"$app\" to quit" >/dev/null 2>&1 || true
    fi
  done
  [[ -n "${pids// /}" ]] || return 0
  local _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    alive=0
    for pid in $pids; do
      kill -0 "$pid" 2>/dev/null && alive=1
    done
    [[ "$alive" -eq 0 ]] && return 0
    sleep 0.3
  done
  for pid in $pids; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  sleep 0.5
  for pid in $pids; do
    if kill -0 "$pid" 2>/dev/null; then
      die "Facet ($BUNDLE, pid $pid) ne s'est pas quitté. Aucune bascule."
    fi
  done
}

switch_hold() {
  step "Bascule du code et du client"
  local rc=0
  bash "$MAC/switch-update.sh" --code "$CODE" --prepared "$WORK" --root "$ROOT" --hold || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "La bascule n'est pas allée au bout. Le bundle n'a pas été remplacé." >&2
    if [[ -n "$(journal_path || true)" ]]; then
      echo "  Reprendre : $(quoted_cmd --resume)" >&2
      echo "  Annuler   : $(quoted_cmd --rollback)" >&2
    fi
    exit "$rc"
  fi
  PHASE="held"
  write_state
  orch_failpoint after-switch
}

switch_resume_hold() {
  local rc=0
  bash "$MAC/switch-update.sh" --code "$CODE" --root "$ROOT" --resume --hold || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "La reprise de la bascule a échoué." >&2
    echo "  Réessayer : $(quoted_cmd --resume)" >&2
    echo "  Annuler   : $(quoted_cmd --rollback)" >&2
    exit "$rc"
  fi
  PHASE="held"
  AFTER="$(git -C "$CODE" rev-parse HEAD)"
  write_state
}

deploy_bundle() {
  step "Installation du bundle"
  if [[ -z "${FACET_ORCH_REBUILD_CMD:-}" ]]; then
    command -v swiftc >/dev/null 2>&1 || die "swiftc est introuvable. La bascule est tenue : $(quoted_cmd --resume) ou $(quoted_cmd --rollback)"
  fi
  local -a args
  args=(--dest "$BUNDLE" --skip-client --keep-previous)
  if [[ "$DEPS" -eq 0 ]]; then
    args+=(--skip-install)
    DEPLOY_NOTE="bundle installé, venv non modifié (--skip-install)"
  else
    DEPLOY_NOTE="bundle installé, install.sh a mis à jour le venv (hors transaction)"
  fi
  local log rc=0 line
  log="$(mktemp)"
  if [[ -n "${FACET_ORCH_REBUILD_CMD:-}" ]]; then
    FACET_ORCH_CODE="$CODE" bash "$FACET_ORCH_REBUILD_CMD" "${args[@]}" >"$log" 2>&1 || rc=$?
  else
    bash "$CODE/rebuild-deploy-mac.sh" "${args[@]}" >"$log" 2>&1 || rc=$?
  fi
  cat "$log"
  line="$(awk -F= '$1=="PREVIOUS_BUNDLE"{print substr($0,index($0,"=")+1); exit}' "$log" || true)"
  rm -f "$log"
  [[ -n "$line" ]] && PREVIOUS="$line"
  if [[ "$rc" -ne 0 ]]; then
    echo "L'installation a échoué. Le code tenu va être ramené à l'ancienne version pour ne pas laisser code et bundle divergents." >&2
    recover_after_switch "install"
    exit 1
  fi
  PHASE="deployed"
  write_state
  orch_failpoint after-deploy
}

run_priv() {
  if [[ "$1" -eq 1 ]]; then
    shift
    sudo "$@"
  else
    shift
    "$@"
  fi
}

parent_needs_sudo() {
  local dir="$1"
  while [[ ! -d "$dir" ]]; do
    dir="$(dirname "$dir")"
  done
  [[ -w "$dir" ]] && return 1
  return 0
}

restore_previous_bundle() {
  [[ -n "$PREVIOUS" && -e "$PREVIOUS" ]] || return 0
  local use=0
  if parent_needs_sudo "$(dirname "$BUNDLE")"; then
    use=1
    info "sudo est demandé pour remettre l'ancien bundle."
  fi
  if [[ -e "$BUNDLE" || -L "$BUNDLE" ]]; then
    run_priv "$use" rm -rf -- "$BUNDLE"
  fi
  run_priv "$use" mv -- "$PREVIOUS" "$BUNDLE"
  PREVIOUS=""
  info "Ancien bundle remis en place : $BUNDLE"
}

remove_previous_bundle() {
  [[ -n "$PREVIOUS" && -e "$PREVIOUS" ]] || return 0
  local use=0
  if parent_needs_sudo "$(dirname "$PREVIOUS")"; then
    use=1
  fi
  run_priv "$use" rm -rf -- "$PREVIOUS" || info "Ancien bundle encore présent : $PREVIOUS"
  PREVIOUS=""
}

recover_after_switch() {
  local why="$1" rc=0
  bash "$MAC/switch-update.sh" --code "$CODE" --root "$ROOT" --rollback || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "Le retour du code a échoué. Le bundle n'a pas été remis en place. Ne relancez pas Facet. Sauvegarde : ${SNAP:-inconnue}." >&2
    return 1
  fi
  if ! restore_previous_bundle; then
    echo "L'ancien bundle n'a pas pu être remis en place. Ne relancez pas Facet." >&2
    return 1
  fi
  PHASE=""
  echo "Code et client sont revenus à ${BEFORE:0:12}. Facet n'a pas été relancé." >&2
  if [[ "$DEPS" -eq 1 ]]; then
    echo "Les dépendances Python ont changé. Elles ne sont pas dans la transaction de bascule : revenir au code précédent ne restaure pas les paquets. La sauvegarde ne contient le gel pip que lorsque le Python configuré est le venv du clone ; ce gel n'a pas été réappliqué, ce n'est pas une restauration vérifiée." >&2
    echo "Ne démarrez pas Facet tant que le venv n'a pas été réaligné : bash install.sh --skip-client" >&2
  else
    echo "Le venv n'a pas été modifié par cette tentative ($why)." >&2
  fi
  echo "Sauvegarde : ${SNAP:-aucune}." >&2
  rm -f "$STATE"
}

verify_disk() {
  step "Contrôle code, client et bundle"
  if [[ "$(git -C "$CODE" rev-parse HEAD)" != "$AFTER" ]]; then
    echo "HEAD n'est pas le commit préparé." >&2
    return 1
  fi
  if [[ -f "$WORK/client/dist/client/browser/index.html" ]]; then
    if ! diff -rq "$WORK/client/dist" "$CODE/client/dist" >/dev/null; then
      echo "client/dist servi n'est pas celui du worktree." >&2
      return 1
    fi
  fi
  local embedded=""
  if [[ -f "$BUNDLE/Contents/Info.plist" ]]; then
    embedded="$(/usr/libexec/PlistBuddy -c 'Print :FacetBuildCommit' "$BUNDLE/Contents/Info.plist" 2>/dev/null || true)"
  fi
  if [[ -z "$embedded" || "$embedded" != "$AFTER" ]]; then
    echo "le bundle embarque '${embedded:-rien}', pas $AFTER." >&2
    return 1
  fi
  info "Code, client et bundle sont au commit ${AFTER:0:12}"
}

verify_server() {
  step "Relance et contrôle du serveur"
  local started=0
  if (
    unset DB_PATH FACET_CONFIG FACET_CODE FACET_PORT FACET_ACCESS_KEY || true
    export FACET_INSTALL_ROOT="$ROOT"
    export FACET_ORCH_PUBLISHING=1
    export FACET_LAUNCHER_QUIET=1
    export FACET_LAUNCHER_NO_OPEN=1
    bash "$MAC/launch-facet.sh" run
  ); then
    started=1
  fi
  if [[ "$started" -ne 1 ]]; then
    echo "Le serveur n'a pas démarré." >&2
    return 1
  fi
  local keyfile="$ROOT/data/access.key" key bare auth
  if [[ ! -f "$keyfile" ]]; then
    echo "Clé d'accès absente." >&2
    return 1
  fi
  key="$(tr -d '\r\n' <"$keyfile")"
  if [[ -z "$key" ]]; then
    echo "Clé d'accès vide." >&2
    return 1
  fi
  bare="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 4 \
    "http://${HOST}:${PORT}/health" || true)"
  if [[ "$bare" != "403" ]]; then
    echo "sans clé, /health a répondu ${bare:-rien} (attendu 403)." >&2
    return 1
  fi
  auth="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 4 \
    -H "X-Facet-Access-Key: ${key}" "http://${HOST}:${PORT}/health" || true)"
  if [[ "$auth" != "200" ]]; then
    echo "avec la clé, /health a répondu ${auth:-rien} (attendu 200)." >&2
    return 1
  fi
  info "Serveur actif : /health refuse sans clé (403) et répond avec la clé (200). La clé n'est pas affichée."
  SERVER_NOTE="serveur vérifié, clé non affichée"
  if [[ "$(physical "$(dirname "$BUNDLE")")/$(basename "$BUNDLE")" == "/Applications/Facet.app" ]]; then
    open "$BUNDLE" || info "Le serveur est vérifié. Ouvrez $BUNDLE à la main."
  fi
}

release_held() {
  bash "$MAC/switch-update.sh" --code "$CODE" --root "$ROOT" --release
}

deps_warning() {
  if [[ "$DEPS" -eq 1 ]]; then
    echo "Dépendances Python : modifiées. Elles ne sont pas dans la transaction de bascule : revenir au code précédent ne restaure pas les paquets. La sauvegarde ne contient le gel pip que lorsque le Python configuré est le venv du clone ; ce gel n'est pas une restauration vérifiée."
  else
    echo "Dépendances Python : inchangées, venv non modifié."
  fi
}

bilan() {
  local result="$1"
  echo
  echo "--- Bilan ---"
  echo "Ancienne version : ${OLD_VER:-inconnue} (${BEFORE:0:12})"
  echo "Nouvelle version : ${NEW_VER:-inconnue} (${AFTER:0:12})"
  echo "Sauvegarde : ${SNAP:-aucune}"
  echo "Préparation : $PREPARE_NOTE"
  echo "Client : $CLIENT_NOTE"
  echo "Bundle avant bascule : $PREBUILD_NOTE"
  echo "Installation : $DEPLOY_NOTE"
  echo "Serveur : $SERVER_NOTE"
  deps_warning
  if [[ "$SCHEMA" -eq 1 ]]; then
    echo "Schéma : modifié. database.py n'a pas été exécuté. Démarrer Facet appliquera init_database."
  else
    echo "Schéma : inchangé."
  fi
  echo "Résultat : $result"
  if [[ "$SCHEMA" -eq 1 ]]; then
    echo "Contrôles manuels : ne pas ouvrir Facet. Le démarrage applique init_database."
    echo "Migration, à lancer vous-même si vous gardez cette version : $PY_RESOLVED $CODE/database.py --db $DB_PATH_RESOLVED"
  else
    echo "Contrôles manuels : ouvrir la galerie dans Facet.app."
  fi
  echo "Publication, seulement après ce contrôle : git push origin master"
  echo "Ne pas pousser vers upstream."
}

finish_success() {
  [[ -n "$OLD_VER" || -z "$BEFORE" ]] || OLD_VER="$(version_at "$BEFORE")"
  [[ -n "$NEW_VER" || -z "$AFTER" ]] || NEW_VER="$(version_at "$AFTER")"
  if [[ "$SCHEMA" -eq 1 ]]; then
    # Starting the viewer runs init_database. Keep the journal so the launcher
    # refuses that start; --rollback can still return code, client and bundle.
    SERVER_NOTE="non relancé : le démarrage migrerait la base. Journal tenu."
    info "Ancien bundle conservé : ${PREVIOUS:-aucun}"
    PHASE="deployed"
    write_state
    bilan "bascule faite, Facet non relancé, aucune migration, aucun push"
    echo "Le journal reste. Le lanceur refuse de démarrer, donc init_database ne part pas tout seul." >&2
    printf 'Après votre propre migration : bash %q --code %q --root %q --release\n' \
      "$MAC/switch-update.sh" "$CODE" "$ROOT" >&2
    echo "Pour revenir avant tout démarrage : $(quoted_cmd --rollback)" >&2
    return 0
  fi
  release_held
  remove_previous_bundle
  rm -f "$STATE"
  bilan "mise à jour terminée, aucun push"
}

verify_and_finish() {
  if ! verify_disk; then
    recover_after_switch "contrôle"
    exit 1
  fi
  if [[ "$SCHEMA" -eq 1 ]]; then
    finish_success
    return 0
  fi
  if ! verify_server; then
    (
      unset DB_PATH FACET_CONFIG FACET_CODE FACET_PORT FACET_ACCESS_KEY || true
      export FACET_INSTALL_ROOT="$ROOT"
      export FACET_LAUNCHER_QUIET=1
      bash "$MAC/launch-facet.sh" stop
    ) || true
    recover_after_switch "serveur"
    exit 1
  fi
  finish_success
}

advance_from_prepared() {
  [[ -f "$SNAP/COMPLETE" ]] || die "sauvegarde absente ou incomplète : ${SNAP:-non définie}. Aucune bascule."
  [[ -n "$AFTER" ]] || AFTER="$(git -C "$WORK" rev-parse HEAD)"
  [[ "$(git -C "$CODE" rev-parse HEAD)" == "$BEFORE" ]] || die "le clone servi n'est plus $BEFORE"
  note_changes
  prebuild_bundle
  orch_failpoint before-switch
  step "Arrêt de l'application ciblée"
  quit_target_app
  switch_hold
  deploy_bundle
  verify_and_finish
}

fresh_pipeline() {
  fetch_upstream
  snapshot_and_check
  prepare_merge
  advance_from_prepared
}

resume_pipeline() {
  read_state || die "rien à reprendre (pas d'état dans $STATE)"
  [[ "$CODE" == "$(physical "$CODE")" ]] || true
  if [[ -n "$(journal_path || true)" ]]; then
    if [[ "$PHASE" == "deployed" ]]; then
      verify_and_finish
      return 0
    fi
    switch_resume_hold
    deploy_bundle
    verify_and_finish
    return 0
  fi
  case "$PHASE" in
    snapshot)
      BEFORE="$(git -C "$CODE" rev-parse HEAD)"
      UPSTREAM="$(git -C "$CODE" rev-parse upstream/master)"
      prepare_merge
      advance_from_prepared
      ;;
    conflict)
      local rc=0
      FACET_GATE_PYTHON="$PY_RESOLVED" \
        bash "$MAC/prepare-update.sh" --code "$CODE" --dest "$WORK" --continue || rc=$?
      if [[ "$rc" -eq 3 ]]; then
        exit 3
      fi
      [[ "$rc" -eq 0 ]] || exit "$rc"
      AFTER="$(git -C "$WORK" rev-parse HEAD)"
      PREPARE_NOTE="conflit résolu"
      advance_from_prepared
      ;;
    prepared)
      [[ -d "$WORK" && -f "$WORK.ready" ]] || die "préparation absente: $WORK"
      AFTER="$(git -C "$WORK" rev-parse HEAD)"
      advance_from_prepared
      ;;
    held)
      AFTER="$(git -C "$CODE" rev-parse HEAD)"
      deploy_bundle
      verify_and_finish
      ;;
    deployed)
      AFTER="$(git -C "$CODE" rev-parse HEAD)"
      verify_and_finish
      ;;
    *)
      die "phase inconnue: ${PHASE:-vide}"
      ;;
  esac
}

cmd_abort() {
  read_state || true
  if [[ -n "$(journal_path || true)" ]]; then
    die "une bascule est tenue. Annulez-la avec $(quoted_cmd --rollback) ; --abort ne défait pas le code déjà basculé."
  fi
  if [[ -e "$WORK" || -e "$WORK.pending" || -e "$WORK.ready" ]]; then
    bash "$MAC/prepare-update.sh" --code "$CODE" --dest "$WORK" --abort
  else
    echo "Aucune préparation à abandonner dans $WORK."
  fi
  rm -f "$STATE"
  echo "Préparation abandonnée. La sauvegarde déjà écrite est conservée. Facet n'a pas été arrêté."
}

cmd_rollback() {
  read_state || true
  if [[ -z "$(journal_path || true)" ]]; then
    echo "Aucune bascule tenue. Pour revenir à une sauvegarde complète : restore-snapshot.sh (dossier vide, pas /Applications). Sauvegarde : ${SNAP:-inconnue}." >&2
    exit 1
  fi
  BEFORE="${BEFORE:-$(awk -F= '$1=="from"{print substr($0,index($0,"=")+1); exit}' "$GIT_DIR/facet-update/journal")}"
  recover_after_switch "rollback demandé"
}

# --- main --------------------------------------------------------------------

resolve_config
orch_failpoint after-resolve
load_git

if [[ "$MODE" == "abort" ]]; then
  preflight
  acquire_lock
  cmd_abort
  exit 0
fi
if [[ "$MODE" == "rollback" ]]; then
  preflight
  acquire_lock
  cmd_rollback
  exit 0
fi

preflight
route_existing
acquire_lock

case "$MODE" in
  continue) resume_pipeline ;;
  resume) resume_pipeline ;;
  run) fresh_pipeline ;;
  *) die "mode inconnu: $MODE" ;;
esac
