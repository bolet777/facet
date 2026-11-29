#!/usr/bin/env bash
# Bascule le clone en service vers une préparation déjà vérifiée.
# Arrête seulement le viewer dont le port, le répertoire et la base
# correspondent à --root. Un autre processus sur ce port bloque la bascule.
#
# Le code (git) et le client (client/dist, hors git) ne changent pas dans une même
# opération atomique. La bascule est donc une transaction avec un journal :
#   1. le client est copié en zone de transit et vérifié, avant tout arrêt ;
#   2. le journal est écrit, le viewer s'arrête ;
#   3. fast-forward du code ;
#   4. l'ancien client est mis de côté, le nouveau prend sa place (deux renommages) ;
#   5. validation (commit, contenu du client), puis nettoyage.
# Chaque étape se déduit de l'état réel (HEAD, présence des dossiers de transit),
# pas du journal seul : une reprise après SIGKILL fonctionne.
# Ce script ne démarre jamais le viewer.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage:
  bash installer/mac/switch-update.sh --code DIR --prepared DIR --root DIR [--hold]
  bash installer/mac/switch-update.sh --code DIR --root DIR --resume [--hold]
  bash installer/mac/switch-update.sh --code DIR --root DIR --rollback
  bash installer/mac/switch-update.sh --code DIR --root DIR --release
  bash installer/mac/switch-update.sh --code DIR --root DIR --check-consistent

Fast-forward du clone --code vers le commit du worktree --prepared, et remplacement
de client/dist par le client construit dans ce worktree. --root est la bibliothèque
de l'instance à arrêter. Le script ne lit pas ~/.config/facet et ne relance jamais
l'application.

--hold valide la bascule mais garde le journal et la préparation, pour qu'un échec
ultérieur (bundle, vérifications) puisse encore --rollback. --release retire le
journal une fois la combinaison publiée. --check-consistent quitte 0 sans rien
écrire quand HEAD et le client sont déjà ceux du journal.

Refuse, sans reset ni clean et sans arrêter quoi que ce soit :
  - un clone ou une préparation avec des modifications locales
  - un commit qui n'est pas un descendant du HEAD actuel
  - un port occupé par un processus qui n'est pas ce viewer
  - un client qui ne peut pas être copié et vérifié : rien n'est arrêté

Une fois le viewer arrêté, une interruption laisse un journal dans
<.git>/facet-update. Tant qu'il existe, le lanceur refuse de démarrer.
  --resume    termine la bascule (code et client à la nouvelle version)
  --rollback  revient à l'ancienne version (code et client)
Les deux se déduisent de l'état réel, peuvent être relancés après une nouvelle
interruption, et gardent vos modifications locales. S'ils ne reconnaissent pas
l'état (HEAD ni ancien ni nouveau), ils s'arrêtent sans rien changer.

Variables de test : FACET_UPDATE_FAILPOINT (copy-client, stage-corrupt, after-stop,
after-merge, mid-swap, before-validate, rollback-mid) interrompt à cet endroit ;
FACET_UPDATE_CRASH=1 le fait par SIGKILL, sans piège EXIT.
EOF
}

CODE=""
PREPARED=""
ROOT=""
MODE="switch"
HOLD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --code) CODE="${2:-}"; shift 2 ;;
    --prepared) PREPARED="${2:-}"; shift 2 ;;
    --root) ROOT="${2:-}"; shift 2 ;;
    --resume) MODE="resume"; shift ;;
    --rollback) MODE="rollback"; shift ;;
    --release) MODE="release"; shift ;;
    --check-consistent) MODE="check"; shift ;;
    --hold) HOLD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "Bascule refusée: $1" >&2; exit 1; }

[[ -n "$CODE" && -n "$ROOT" ]] || die "--code et --root sont obligatoires"
if [[ "$MODE" == switch ]]; then
  [[ -n "$PREPARED" ]] || die "--prepared est obligatoire"
  [[ -d "$PREPARED" ]] || die "un des dossiers est absent"
else
  [[ -z "$PREPARED" ]] || die "--prepared ne s'utilise pas avec --$MODE : le journal le connaît"
fi
[[ -d "$CODE" && -d "$ROOT" ]] || die "un des dossiers est absent"
[[ -f "$ROOT/install.env" ]] || die "install.env absent dans $ROOT"

physical() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }

refuse_apps() {
  case "$1" in
    /Applications|/Applications/*|/Users/*/Applications|/Users/*/Applications/*)
      die "ne pas basculer un chemin Applications ($1)"
      ;;
  esac
}

CODE_TOP="$(physical "$(git -C "$CODE" rev-parse --show-toplevel)")"
ROOT_PHYS="$(physical "$ROOT")"
refuse_apps "$CODE_TOP"
refuse_apps "$ROOT_PHYS"

GIT_DIR_ABS="$(git -C "$CODE_TOP" rev-parse --absolute-git-dir)"
TXN="$GIT_DIR_ABS/facet-update"
JOURNAL="$TXN/journal"
DIST="$CODE_TOP/client/dist"
NEXT="$TXN/client.next"
PREV="$TXN/client.prev"
ABSENT="$TXN/client.prev.absent"

# --- helpers ---------------------------------------------------------------

# FACET_UPDATE_FAILPOINT=name stops here, as a crash would. FACET_UPDATE_CRASH=1
# makes it a SIGKILL: no trap, no message, only what is on disk.
failpoint() {
  [[ "${FACET_UPDATE_FAILPOINT:-}" == "$1" ]] || return 0
  if [[ -n "${FACET_UPDATE_CRASH:-}" ]]; then
    kill -KILL $$
  fi
  echo "Interruption simulée ($1)." >&2
  exit 1
}

# Content identity of a client tree: relative paths, bytes, and symlink targets.
tree_hash() {
  python3 - "$1" <<'PY'
import hashlib, os, sys

root = sys.argv[1]
if not os.path.isdir(root):
    print("absent")
    raise SystemExit
h = hashlib.sha256()
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    entries = sorted(filenames + [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))])
    for name in entries:
        path = os.path.join(dirpath, name)
        h.update(os.path.relpath(path, root).encode() + b"\0")
        if os.path.islink(path):
            h.update(b"L" + os.readlink(path).encode())
        else:
            with open(path, "rb") as fh:
                h.update(fh.read())
        h.update(b"\0")
print(h.hexdigest())
PY
}

jget() { awk -F= -v k="$1" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$JOURNAL"; }

# Rewritten whole through a rename: a crash cannot leave a half journal.
write_journal() { # FROM TO PREPARED STAGED HAD_OLD OLD_HASH NEW_HASH
  printf 'from=%s\nto=%s\nprepared=%s\nroot=%s\nstaged_client=%s\nhad_old_client=%s\nold_hash=%s\nnew_hash=%s\n' \
    "$1" "$2" "$3" "$ROOT_PHYS" "$4" "$5" "$6" "$7" >"$JOURNAL.tmp"
  chmod 600 "$JOURNAL.tmp"
  mv "$JOURNAL.tmp" "$JOURNAL"
}

SELF="bash installer/mac/switch-update.sh --code \"$CODE_TOP\" --root \"$ROOT_PHYS\""
ARMED=0
on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 && "$ARMED" -eq 1 && -f "$JOURNAL" ]]; then
    local head from to
    head="$(git -C "$CODE_TOP" rev-parse HEAD 2>/dev/null || echo '?')"
    from="$(jget from)"
    to="$(jget to)"
    {
      echo
      echo "Bascule interrompue. Le viewer est arrêté : ne le relancez pas avant d'avoir terminé ou annulé."
      echo "  code : HEAD ${head:0:12} (ancien ${from:0:12}, nouveau ${to:0:12})"
      printf '  client : '
      if [[ -d "$NEXT" && ! -e "$PREV" && ! -e "$ABSENT" ]]; then echo "ancien en place, nouveau en transit"
      elif [[ -d "$NEXT" ]]; then echo "remplacement en cours (client/dist peut manquer)"
      elif [[ -e "$PREV" || -e "$ABSENT" ]]; then echo "nouveau en place, ancien conservé"
      else echo "inchangé"; fi
      echo "  Terminer (nouvelle version) : $SELF --resume"
      echo "  Annuler  (ancienne version) : $SELF --rollback"
      echo "Le lanceur refuse de démarrer tant que cette bascule n'est pas terminée ou annulée."
    } >&2
  fi
  exit "$rc"
}
trap on_exit EXIT

# Identity comes from this library only. A caller DB_PATH must not redirect the stop.
stop_viewer() {
  (
    unset DB_PATH FACET_CONFIG FACET_CODE FACET_PORT FACET_ACCESS_KEY || true
    export FACET_INSTALL_ROOT="$ROOT_PHYS"
    export FACET_LAUNCHER_QUIET="${FACET_LAUNCHER_QUIET:-1}"
    bash "$SCRIPT_DIR/launch-facet.sh" stop
  )
}

drop_transaction() { rm -rf "$TXN"; }

# --- steps shared by the forward path and --resume --------------------------

# Idempotent. Reads where things are: client.next (consumed by the last rename),
# client.prev / client.prev.absent (the first rename done).
swap_client() {
  [[ -d "$NEXT" ]] || return 0
  if [[ ! -e "$PREV" && ! -e "$ABSENT" ]]; then
    if [[ -e "$DIST" || -L "$DIST" ]]; then
      mv "$DIST" "$PREV"
    else
      : >"$ABSENT"
    fi
  fi
  failpoint mid-swap
  if [[ -e "$DIST" || -L "$DIST" ]]; then
    die "client/dist existe déjà alors que la bascule est en cours ($DIST). Déplacez-le puis relancez --resume, ou annulez avec --rollback"
  fi
  mv "$NEXT" "$DIST"
}

apply() {
  local from to head staged new_hash
  from="$(jget from)"
  to="$(jget to)"
  staged="$(jget staged_client)"
  new_hash="$(jget new_hash)"
  [[ -n "$from" && -n "$to" ]] || die "journal incomplet ($JOURNAL)"

  head="$(git -C "$CODE_TOP" rev-parse HEAD)"
  if [[ "$head" == "$from" ]]; then
    git -C "$CODE_TOP" merge --ff-only "$to" >/dev/null \
      || die "git a refusé l'avance vers $to. Le code n'a pas été modifié"
  elif [[ "$head" != "$to" ]]; then
    die "HEAD ($head) n'est ni l'ancien commit ($from) ni le nouveau ($to). Rien n'a été modifié. Corrigez à la main, puis relancez"
  fi
  failpoint after-merge

  if [[ "$staged" == 1 ]]; then
    swap_client
  fi
  failpoint before-validate

  [[ "$(git -C "$CODE_TOP" rev-parse HEAD)" == "$to" ]] || die "validation: HEAD n'est pas $to"
  if [[ "$staged" == 1 ]]; then
    [[ -f "$DIST/client/browser/index.html" ]] || die "validation: client/dist n'a pas index.html"
    [[ "$(tree_hash "$DIST")" == "$new_hash" ]] || die "validation: client/dist n'est pas le client préparé"
    [[ ! -d "$NEXT" ]] || die "validation: le client est encore en transit"
  fi

  # The orchestrator still has to install the bundle. Keep the journal so a later
  # failure can --rollback; --release drops it once that combination is confirmed.
  if [[ "$HOLD" -eq 1 ]]; then
    ARMED=0
    echo "Bascule tenue : $(git -C "$CODE_TOP" rev-parse HEAD). Le journal reste jusqu'à --release ou --rollback."
    return 0
  fi

  local prepared
  prepared="$(jget prepared)"
  if [[ -n "$prepared" && -d "$prepared" ]]; then
    git -C "$CODE_TOP" worktree remove --force "$prepared"
  fi
  rm -f "$prepared.ready"
  drop_transaction
  ARMED=0
  echo "Bascule terminée : $(git -C "$CODE_TOP" rev-parse HEAD)"
}

# --- --resume / --rollback -----------------------------------------------------

recover_prelude() {
  [[ -f "$JOURNAL" ]] || die "aucune bascule interrompue (pas de journal dans $TXN)"
  [[ "$(jget root)" == "$ROOT_PHYS" ]] || die "ce journal concerne une autre bibliothèque ($(jget root))"
  ARMED=1
  if ! stop_viewer; then
    echo "Arrêt refusé: un autre processus occupe le port. Rien n'a été modifié." >&2
    exit 1
  fi
}

rollback() {
  local from to head had_old old_hash
  from="$(jget from)"
  to="$(jget to)"
  had_old="$(jget had_old_client)"
  old_hash="$(jget old_hash)"
  [[ -n "$from" && -n "$to" ]] || die "journal incomplet ($JOURNAL)"

  head="$(git -C "$CODE_TOP" rev-parse HEAD)"
  if [[ "$head" == "$to" ]]; then
    # --keep: local changes survive, and git refuses (changing nothing) if one of them
    # sits on a file the update changed.
    git -C "$CODE_TOP" reset -q --keep "$from" \
      || die "git ne peut pas revenir à $from sans écraser une modification locale. Rien n'a été modifié. Mettez-la de côté puis relancez --rollback, ou terminez avec --resume"
  elif [[ "$head" != "$from" ]]; then
    die "HEAD ($head) n'est ni l'ancien commit ($from) ni le nouveau ($to). Rien n'a été modifié. Corrigez à la main, puis relancez"
  fi
  failpoint rollback-mid

  if [[ -e "$PREV" ]]; then
    rm -rf "$DIST"
    mv "$PREV" "$DIST"
  elif [[ -e "$ABSENT" ]]; then
    rm -rf "$DIST"
    rm -f "$ABSENT"
  fi
  rm -rf "$NEXT"

  [[ "$(git -C "$CODE_TOP" rev-parse HEAD)" == "$from" ]] || die "validation: HEAD n'est pas revenu à $from"
  if [[ "$had_old" == 1 ]]; then
    [[ "$(tree_hash "$DIST")" == "$old_hash" ]] || die "validation: client/dist n'est pas l'ancien client"
  elif [[ "$(jget staged_client)" == 1 ]]; then
    [[ ! -e "$DIST" ]] || die "validation: client/dist devrait être absent, il n'y en avait pas avant la bascule"
  fi
  drop_transaction
  ARMED=0
  echo "Retour à l'ancienne version : $(git -C "$CODE_TOP" rev-parse HEAD). La préparation est conservée pour une nouvelle tentative. Le viewer n'a pas été relancé."
}

# Read-only. Exit 0 when the journal's new commit and client are already in place.
check_consistent() {
  [[ -f "$JOURNAL" ]] || exit 1
  local to staged new_hash head
  to="$(jget to)"
  staged="$(jget staged_client)"
  new_hash="$(jget new_hash)"
  [[ -n "$to" ]] || exit 1
  head="$(git -C "$CODE_TOP" rev-parse HEAD)"
  [[ "$head" == "$to" ]] || exit 1
  if [[ "$staged" == 1 ]]; then
    [[ -f "$DIST/client/browser/index.html" ]] || exit 1
    [[ "$(tree_hash "$DIST")" == "$new_hash" ]] || exit 1
    [[ ! -d "$NEXT" ]] || exit 1
  fi
  exit 0
}

# Drop the journal after a held switch, once code and client match its new side.
# Does not stop the viewer and does not move HEAD.
release_journal() {
  [[ -f "$JOURNAL" ]] || die "aucun journal à retirer"
  local to staged new_hash head prepared
  to="$(jget to)"
  staged="$(jget staged_client)"
  new_hash="$(jget new_hash)"
  head="$(git -C "$CODE_TOP" rev-parse HEAD)"
  [[ "$head" == "$to" ]] || die "HEAD ($head) n'est pas le commit tenu ($to). Journal conservé."
  if [[ "$staged" == 1 ]]; then
    [[ -f "$DIST/client/browser/index.html" ]] || die "validation: client/dist n'a pas index.html. Journal conservé."
    [[ "$(tree_hash "$DIST")" == "$new_hash" ]] || die "validation: client/dist n'est pas le client préparé. Journal conservé."
  fi
  prepared="$(jget prepared)"
  if [[ -n "$prepared" && -d "$prepared" ]]; then
    git -C "$CODE_TOP" worktree remove --force "$prepared"
  fi
  if [[ -n "$prepared" ]]; then
    rm -f "${prepared}.ready"
  fi
  drop_transaction
  echo "Journal retiré : $(git -C "$CODE_TOP" rev-parse HEAD)"
}

case "$MODE" in
  check) check_consistent ;;
  release) release_journal; exit 0 ;;
  resume) recover_prelude; apply; exit 0 ;;
  rollback) recover_prelude; rollback; exit 0 ;;
esac

# --- forward path ------------------------------------------------------------

PREPARED_PHYS="$(physical "$PREPARED")"
refuse_apps "$PREPARED_PHYS"

[[ ! -e "$JOURNAL" ]] || die "une bascule précédente est inachevée ($JOURNAL). Terminez-la avec --resume ou annulez-la avec --rollback :
  $SELF --resume"
[[ -f "$PREPARED.ready" ]] || die "reçu absent ($PREPARED.ready) : préparer d'abord"
SHA="$(awk -F= '$1 == "sha" { print substr($0, index($0, "=") + 1); exit }' "$PREPARED.ready")"
READY_CODE="$(awk -F= '$1 == "code" { print substr($0, index($0, "=") + 1); exit }' "$PREPARED.ready")"
[[ -n "$SHA" && -n "$READY_CODE" ]] || die "reçu incomplet"
[[ "$READY_CODE" == "$CODE_TOP" ]] || die "cette préparation vise un autre clone"
[[ "$(git -C "$PREPARED" rev-parse HEAD)" == "$SHA" ]] || die "la préparation ne correspond plus à son reçu"

if [[ -n "$(git -C "$CODE_TOP" status --porcelain)" ]]; then
  echo "Modifications locales: aucune fusion, aucun arrêt." >&2
  exit 2
fi
if [[ -n "$(git -C "$PREPARED" status --porcelain)" ]]; then
  die "la préparation n'est plus identique au commit vérifié"
fi

CURRENT="$(git -C "$CODE_TOP" rev-parse HEAD)"
if [[ "$CURRENT" == "$SHA" ]]; then
  echo "Le clone est déjà à ce commit."
  exit 0
fi
if ! git -C "$CODE_TOP" merge-base --is-ancestor "$CURRENT" "$SHA"; then
  echo "La mise à jour n'est pas un fast-forward. Aucun arrêt, aucune fusion." >&2
  exit 1
fi

# 1. Stage and verify the client BEFORE anything is stopped or changed. A failure here
#    leaves the old version running; the staging area is discarded.
stage_client() {
  local src="$PREPARED/client/dist" got
  rm -rf "$TXN"
  mkdir -p "$TXN" || return 1
  chmod 700 "$TXN"
  STAGED=0
  HAD_OLD=0
  OLD_HASH=""
  NEW_HASH=""
  if [[ -e "$DIST" || -L "$DIST" ]]; then
    HAD_OLD=1
    OLD_HASH="$(tree_hash "$DIST")" || return 1
  fi
  [[ -f "$src/client/browser/index.html" ]] || return 0
  # mv between the transit area and client/ must be a rename, not a copy.
  [[ "$(stat -f %d "$TXN")" == "$(stat -f %d "$CODE_TOP/client" 2>/dev/null || stat -f %d "$CODE_TOP")" ]] \
    || { echo "client/ et $TXN sont sur des volumes différents : le remplacement ne serait pas un renommage." >&2; return 1; }
  cp -RP "$src" "$NEXT" || return 1
  if [[ "${FACET_UPDATE_FAILPOINT:-}" == "copy-client" ]]; then
    # A copy cut short: half the files exist, then the process dies.
    find "$NEXT" -type f | sort | awk 'NR % 2 == 0' | xargs rm -f
    failpoint copy-client
  fi
  if [[ "${FACET_UPDATE_FAILPOINT:-}" == "stage-corrupt" ]]; then
    printf 'corrupt\n' >"$NEXT/client/browser/index.html"
  fi
  NEW_HASH="$(tree_hash "$src")" || return 1
  got="$(tree_hash "$NEXT")" || return 1
  [[ "$got" == "$NEW_HASH" ]] || { echo "La copie du client ne correspond pas au client préparé." >&2; return 1; }
  STAGED=1
}

if ! stage_client; then
  drop_transaction
  echo "Le client n'a pas pu être préparé. Rien n'a été modifié et le viewer n'a pas été arrêté." >&2
  exit 1
fi

# 2. The journal exists from here: any failure is recoverable by --resume / --rollback.
write_journal "$CURRENT" "$SHA" "$PREPARED_PHYS" "$STAGED" "$HAD_OLD" "$OLD_HASH" "$NEW_HASH"
ARMED=1

# Identity comes from this library only. A caller DB_PATH must not redirect the stop.
if ! stop_viewer; then
  ARMED=0
  drop_transaction
  echo "Arrêt refusé: un autre processus occupe le port. Aucune fusion." >&2
  exit 1
fi
failpoint after-stop

# 3 to 5.
apply
