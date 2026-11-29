#!/usr/bin/env bash
# Prépare une mise à jour hors du clone que le viewer sert.
# git fetch peut tourner pendant que l'application est ouverte.
# Le clone en service n'est ni fusionné, ni extrait, ni arrêté.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage: bash installer/mac/prepare-update.sh --code DIR --dest DIR [OPTIONS]

Récupère la référence distante, extrait ce commit dans un worktree détaché
et y lance la vérification. Le clone --code n'est pas modifié.

Options:
  --code DIR       Clone servi par l'application. Obligatoire.
  --dest DIR       Worktree à créer, hors de ce clone. Obligatoire.
  --remote NAME    Dépôt distant à récupérer. Défaut : upstream.
  --branch NAME    Branche distante. Défaut : master.
  --commit SHA     Commit déjà présent. Sans fetch.
  --verify-cmd CMD Commande lancée dans le worktree. Défaut :
                   bash installer/mac/verify-launcher-config.sh
                   lorsqu'elle existe dans le commit préparé.

Un échec de vérification ou de construction efface le worktree.
Le clone en service reste sur son commit. Rien n'est réinitialisé.
EOF
}

CODE=""
DEST=""
REMOTE="upstream"
BRANCH="master"
COMMIT=""
VERIFY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --code) CODE="${2:-}"; shift 2 ;;
    --dest) DEST="${2:-}"; shift 2 ;;
    --remote) REMOTE="${2:-}"; shift 2 ;;
    --branch) BRANCH="${2:-}"; shift 2 ;;
    --commit) COMMIT="${2:-}"; shift 2 ;;
    --verify-cmd) VERIFY="${2:-}"; shift 2 ;;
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
[[ ! -e "$DEST" ]] || die "la destination existe déjà: $DEST"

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

git -C "$CODE_TOP" worktree add -q --detach "$DEST" "$COMMIT"

drop_worktree() {
  git -C "$CODE_TOP" worktree remove --force "$DEST"
}

if [[ -z "$VERIFY" ]]; then
  if [[ -f "$DEST/installer/mac/verify-launcher-config.sh" ]]; then
    VERIFY="bash installer/mac/verify-launcher-config.sh"
  else
    drop_worktree
    die "précisez --verify-cmd : ce commit n'a pas de contrôle isolé connu"
  fi
fi

if ! (cd "$DEST" && bash -c "$VERIFY"); then
  drop_worktree
  echo "La vérification a échoué. Le clone en service n'a pas changé." >&2
  exit 1
fi

changed="$(git -C "$CODE_TOP" diff --name-only "$BEFORE" "$COMMIT" || true)"
needs_client=0
if printf '%s\n' "$changed" | grep -qE '^(client/|i18n/)'; then
  needs_client=1
fi
# Test only: prove a client-build failure removes the worktree and leaves the live clone.
if [[ "${FACET_UPDATE_FAILPOINT:-}" == "client-build" ]]; then
  needs_client=1
fi
if [[ "$needs_client" -eq 1 ]]; then
  built=0
  if [[ "${FACET_UPDATE_FAILPOINT:-}" == "client-build" ]]; then
    built=1
  elif [[ ! -f "$DEST/client/package.json" ]]; then
    drop_worktree
    echo "client/ ou i18n/ change, mais client/package.json est absent. Le clone en service n'a pas changé." >&2
    exit 1
  elif (cd "$DEST/client" && npm ci && npm run build); then
    built=0
  else
    built=1
  fi
  if [[ "$built" -ne 0 ]]; then
    drop_worktree
    echo "La construction du client a échoué. Le clone en service n'a pas changé." >&2
    exit 1
  fi
fi

if [[ "$(git -C "$CODE_TOP" rev-parse HEAD)" != "$BEFORE" ]]; then
  drop_worktree
  die "le clone en service a changé pendant la préparation"
fi

printf 'sha=%s\ncode=%s\n' "$COMMIT" "$CODE_TOP" >"$DEST.ready"
chmod 600 "$DEST.ready"
echo "Préparation prête : $DEST"
echo "HEAD du clone en service : $BEFORE"
