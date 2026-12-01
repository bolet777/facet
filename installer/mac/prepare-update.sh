#!/usr/bin/env bash
# Prépare une mise à jour hors du clone que le viewer sert.
# Le résultat est un descendant du commit courant du fork qui intègre l'amont :
# un worktree détaché au HEAD du clone en service, où l'amont est fusionné.
# git fetch peut tourner pendant que l'application est ouverte.
# Le clone en service n'est ni fusionné, ni extrait, ni arrêté, et rien n'est poussé.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bash installer/mac/prepare-update.sh --code DIR --dest DIR [OPTIONS]
       bash installer/mac/prepare-update.sh --code DIR --dest DIR --continue [--verify-cmd CMD]
       bash installer/mac/prepare-update.sh --code DIR --dest DIR --abort

Récupère la référence amont, crée un worktree détaché au HEAD actuel du clone
--code (le fork, avec son intégration macOS), y fusionne l'amont, puis lance la
vérification et, si client/ ou i18n/ change, la construction du client. Le résultat
descend du HEAD du fork : switch-update.sh l'avance en fast-forward.

Options:
  --code DIR       Clone servi par l'application. Obligatoire.
  --dest DIR       Worktree à créer, hors de ce clone. Obligatoire.
  --remote NAME    Dépôt distant à récupérer. Défaut : upstream.
  --branch NAME    Branche distante. Défaut : master.
  --commit SHA     Commit amont déjà présent à intégrer. Sans fetch.
  --verify-cmd CMD Commande lancée dans le worktree. Défaut :
                   bash installer/mac/verify-launcher-config.sh
                   lorsqu'elle existe dans le résultat, suivie de
                   installer/mac/verify-update-gates.sh (ruff et tests ciblés,
                   avec FACET_GATE_PYTHON) lorsqu'il existe aussi.
  --continue       Reprend une préparation en conflit, une fois les fichiers
                   résolus et ajoutés (git add) dans le worktree.
  --abort          Abandonne explicitement une préparation et efface son worktree.

Codes de sortie : 0 prête (ou rien à intégrer), 1 refusée ou échouée,
2 modifications locales, 3 conflit à résoudre.

Un échec de vérification ou de construction efface le worktree, sauf si vous y
avez résolu un conflit : ce travail n'est jamais effacé, seul --abort l'efface.
Le clone en service reste sur son commit. Rien n'est réinitialisé.
EOF
}

CODE=""
DEST=""
REMOTE="upstream"
BRANCH="master"
COMMIT=""
VERIFY=""
MODE="prepare"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --code) CODE="${2:-}"; shift 2 ;;
    --dest) DEST="${2:-}"; shift 2 ;;
    --remote) REMOTE="${2:-}"; shift 2 ;;
    --branch) BRANCH="${2:-}"; shift 2 ;;
    --commit) COMMIT="${2:-}"; shift 2 ;;
    --verify-cmd) VERIFY="${2:-}"; shift 2 ;;
    --continue) MODE="continue"; shift ;;
    --abort) MODE="abort"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "Préparation refusée: $1" >&2; exit 1; }

[[ -n "$CODE" && -n "$DEST" ]] || die "--code et --dest sont obligatoires"
[[ -d "$CODE" ]] || die "clone absent: $CODE"
git -C "$CODE" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "pas un dépôt git: $CODE"

physical() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }

refuse_apps() {
  case "$1" in
    /Applications|/Applications/*|/Users/*/Applications|/Users/*/Applications/*)
      die "ne pas préparer une mise à jour dans Applications ($1)"
      ;;
  esac
}

CODE_TOP="$(physical "$(git -C "$CODE" rev-parse --show-toplevel)")"
refuse_apps "$CODE_TOP"
refuse_apps "$DEST"

PENDING="$DEST.pending"
READY="$DEST.ready"

pending_field() {
  awk -F= -v k="$1" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$PENDING"
}

# Rewritten whole, never appended: a crash cannot leave a half line.
write_pending() { # BEFORE UPSTREAM RESOLVED
  printf 'before=%s\nupstream=%s\ncode=%s\nresolved=%s\n' "$1" "$2" "$CODE_TOP" "$3" >"$PENDING.tmp"
  chmod 600 "$PENDING.tmp"
  mv "$PENDING.tmp" "$PENDING"
}

drop_worktree() {
  git -C "$CODE_TOP" worktree remove --force "$DEST"
  rm -f "$PENDING"
}

conflict_instructions() {
  cat >&2 <<EOF
Conflit à résoudre. Le clone en service n'a pas changé et son viewer tourne toujours.
La fusion est en cours dans : $DEST
Fichiers en conflit :
$(git -C "$DEST" diff --name-only --diff-filter=U | sed 's/^/  /')

Pour continuer :
  1. cd "$DEST"  puis éditez les fichiers, et git add chacun d'eux.
  2. bash installer/mac/prepare-update.sh --code "$CODE_TOP" --dest "$DEST" --continue
     (conclut la fusion, lance la vérification et la construction, écrit le reçu)
Pour abandonner : bash installer/mac/prepare-update.sh --code "$CODE_TOP" --dest "$DEST" --abort
Rien n'est effacé tant que vous n'avez pas demandé --abort.
EOF
}

# Verification, client build, receipt. $1 = BEFORE, $2 = 1 when a conflict was resolved by hand.
finish() {
  local before="$1" resolved="$2" result changed needs_client built

  fail() { # MESSAGE
    if [[ "$resolved" == 1 ]]; then
      echo "$1 Le travail de résolution est conservé dans $DEST ; corrigez puis relancez --continue. Le clone en service n'a pas changé." >&2
    else
      drop_worktree
      echo "$1 Le clone en service n'a pas changé." >&2
    fi
    exit 1
  }

  if [[ -z "$VERIFY" ]]; then
    if [[ -f "$DEST/installer/mac/verify-launcher-config.sh" ]]; then
      VERIFY="bash installer/mac/verify-launcher-config.sh"
      if [[ -f "$DEST/installer/mac/verify-update-gates.sh" ]]; then
        VERIFY="$VERIFY && bash installer/mac/verify-update-gates.sh"
      fi
    else
      fail "Précisez --verify-cmd : ce résultat n'a pas de contrôle isolé connu."
    fi
  fi

  if ! (cd "$DEST" && bash -c "$VERIFY"); then
    fail "La vérification a échoué."
  fi

  result="$(git -C "$DEST" rev-parse HEAD)"
  changed="$(git -C "$CODE_TOP" diff --name-only "$before" "$result" || true)"
  needs_client=0
  if printf '%s\n' "$changed" | grep -qE '^(client/|i18n/)'; then
    needs_client=1
  fi
  # Test only: prove a client-build failure leaves the live clone and writes no receipt.
  if [[ "${FACET_UPDATE_FAILPOINT:-}" == "client-build" ]]; then
    needs_client=1
  fi
  if [[ "$needs_client" -eq 1 ]]; then
    built=0
    if [[ "${FACET_UPDATE_FAILPOINT:-}" == "client-build" ]]; then
      built=1
    elif [[ ! -f "$DEST/client/package.json" ]]; then
      fail "client/ ou i18n/ change, mais client/package.json est absent."
    elif (cd "$DEST/client" && npm ci && npm run build); then
      built=0
    else
      built=1
    fi
    if [[ "$built" -ne 0 ]]; then
      fail "La construction du client a échoué."
    fi
  fi

  if [[ "$(git -C "$CODE_TOP" rev-parse HEAD)" != "$before" ]]; then
    fail "Le clone en service a changé pendant la préparation."
  fi
  if [[ -n "$(git -C "$DEST" status --porcelain)" ]]; then
    fail "Le résultat a des modifications non commitées."
  fi

  printf 'sha=%s\ncode=%s\n' "$result" "$CODE_TOP" >"$READY"
  chmod 600 "$READY"
  rm -f "$PENDING"
  echo "Préparation prête : $DEST"
  echo "HEAD du clone en service : $before"
  echo "Résultat à avancer en fast-forward : $result"
}

case "$MODE" in
  abort)
    [[ -e "$DEST" || -e "$PENDING" ]] || die "aucune préparation à abandonner: $DEST"
    if [[ -e "$DEST" ]]; then
      git -C "$CODE_TOP" worktree list --porcelain | grep -qxF "worktree $(physical "$DEST")" \
        || die "$DEST n'est pas un worktree de ce clone"
      git -C "$CODE_TOP" worktree remove --force "$DEST"
    fi
    rm -f "$PENDING" "$READY"
    echo "Préparation abandonnée. Le clone en service n'a pas changé."
    exit 0
    ;;

  continue)
    [[ -f "$PENDING" && -d "$DEST" ]] || die "aucune préparation en conflit à reprendre: $DEST"
    [[ "$(pending_field code)" == "$CODE_TOP" ]] || die "cette préparation vise un autre clone"
    BEFORE="$(pending_field before)"
    UPSTREAM="$(pending_field upstream)"
    [[ -n "$BEFORE" && -n "$UPSTREAM" ]] || die "état de préparation incomplet"
    if [[ "$(git -C "$CODE_TOP" rev-parse HEAD)" != "$BEFORE" ]]; then
      die "le clone en service a changé depuis la préparation. Relancez avec --abort puis une nouvelle préparation"
    fi
    if [[ -n "$(git -C "$DEST" diff --name-only --diff-filter=U)" ]]; then
      conflict_instructions
      exit 3
    fi
    if git -C "$DEST" rev-parse -q --verify MERGE_HEAD >/dev/null; then
      git -C "$DEST" commit -q --no-edit || die "la fusion n'a pas pu être conclue dans $DEST"
    fi
    if [[ -n "$(git -C "$DEST" status --porcelain)" ]]; then
      die "$DEST a des modifications non commitées : commitez-les, ou git add les fichiers résolus"
    fi
    git -C "$DEST" merge-base --is-ancestor "$BEFORE" HEAD 2>/dev/null \
      || die "le résultat ne descend plus du commit en service ($BEFORE)"
    git -C "$DEST" merge-base --is-ancestor "$UPSTREAM" HEAD 2>/dev/null \
      || die "le résultat n'intègre pas le commit amont ($UPSTREAM)"
    rm -f "$READY"
    write_pending "$BEFORE" "$UPSTREAM" 1
    finish "$BEFORE" 1
    exit 0
    ;;
esac

[[ ! -e "$DEST" ]] || die "la destination existe déjà: $DEST"
[[ ! -e "$PENDING" ]] || die "un état de préparation existe déjà: $PENDING"

DEST_PARENT="$(dirname "$DEST")"
mkdir -p "$DEST_PARENT"
DEST_PARENT="$(physical "$DEST_PARENT")"
case "$DEST_PARENT/" in
  "$CODE_TOP"/*)
    die "le worktree doit être hors du clone en service"
    ;;
esac

if [[ -n "$(git -C "$CODE_TOP" status --porcelain)" ]]; then
  echo "Modifications locales: aucune extraction, aucune fusion." >&2
  exit 2
fi

BEFORE="$(git -C "$CODE_TOP" rev-parse HEAD)"

if [[ -z "$COMMIT" ]]; then
  GIT_TERMINAL_PROMPT=0 git -C "$CODE_TOP" fetch "$REMOTE" "$BRANCH"
  COMMIT="$(git -C "$CODE_TOP" rev-parse "$REMOTE/$BRANCH")"
else
  COMMIT="$(git -C "$CODE_TOP" rev-parse "$COMMIT")"
fi

if [[ "$(git -C "$CODE_TOP" rev-parse HEAD)" != "$BEFORE" ]]; then
  die "la récupération a déplacé HEAD"
fi

if git -C "$CODE_TOP" merge-base --is-ancestor "$COMMIT" "$BEFORE"; then
  echo "Rien à intégrer : $COMMIT est déjà dans le clone en service. Aucun worktree créé."
  exit 0
fi

git -C "$CODE_TOP" worktree add -q --detach "$DEST" "$BEFORE"
write_pending "$BEFORE" "$COMMIT" 0

echo "Intégration de $COMMIT dans $BEFORE (worktree $DEST)"
if ! git -C "$DEST" merge --no-edit -m "Merge ${REMOTE}/${BRANCH} (${COMMIT:0:12}) into the fork" "$COMMIT"; then
  if git -C "$DEST" rev-parse -q --verify MERGE_HEAD >/dev/null; then
    conflict_instructions
    exit 3
  fi
  drop_worktree
  die "la fusion de $COMMIT a échoué sans conflit à résoudre (historiques sans ancêtre commun ?). Le clone en service n'a pas changé"
fi

finish "$BEFORE" 0
