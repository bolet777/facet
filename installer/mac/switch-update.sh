#!/usr/bin/env bash
# Bascule le clone en service vers une préparation déjà vérifiée.
# Arrête seulement le viewer dont le port, le répertoire et la base
# correspondent à --root. Un autre processus sur ce port bloque la bascule.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage: bash installer/mac/switch-update.sh --code DIR --prepared DIR --root DIR

Fast-forward du clone --code vers le commit du worktree --prepared.
--root est la bibliothèque de l'instance à arrêter. Le script ne lit pas
~/.config/facet.

Refuse, sans reset ni clean et sans arrêter quoi que ce soit :
  - un clone ou une préparation avec des modifications locales
  - un commit qui n'est pas un descendant du HEAD actuel
  - un port occupé par un processus qui n'est pas ce viewer

L'arrêt du viewer identifié a lieu avant le fast-forward.
FACET_UPDATE_FAILPOINT=after-stop (tests) s'arrête après cet arrêt,
avant toute modification du code.
EOF
}

CODE=""
PREPARED=""
ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --code) CODE="${2:-}"; shift 2 ;;
    --prepared) PREPARED="${2:-}"; shift 2 ;;
    --root) ROOT="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "Bascule refusée: $1" >&2; exit 1; }

[[ -n "$CODE" && -n "$PREPARED" && -n "$ROOT" ]] || die "--code, --prepared et --root sont obligatoires"
[[ -d "$CODE" && -d "$PREPARED" && -d "$ROOT" ]] || die "un des dossiers est absent"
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
PREPARED_PHYS="$(physical "$PREPARED")"
ROOT_PHYS="$(physical "$ROOT")"
refuse_apps "$CODE_TOP"
refuse_apps "$PREPARED_PHYS"
refuse_apps "$ROOT_PHYS"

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

# Identity comes from this library only. A caller DB_PATH must not redirect the stop.
unset DB_PATH FACET_CONFIG FACET_CODE FACET_PORT FACET_ACCESS_KEY || true
export FACET_INSTALL_ROOT="$ROOT_PHYS"
export FACET_LAUNCHER_QUIET="${FACET_LAUNCHER_QUIET:-1}"

if ! bash "$SCRIPT_DIR/launch-facet.sh" stop; then
  echo "Arrêt refusé: un autre processus occupe le port. Aucune fusion." >&2
  exit 1
fi

if [[ "${FACET_UPDATE_FAILPOINT:-}" == "after-stop" ]]; then
  echo "Bascule interrompue après l'arrêt: le code n'a pas été modifié." >&2
  exit 1
fi

if ! git -C "$CODE_TOP" merge --ff-only "$SHA"; then
  echo "La fusion a échoué. Le code n'a pas été modifié." >&2
  exit 1
fi

if [[ -f "$PREPARED/client/dist/client/browser/index.html" ]]; then
  next="$CODE_TOP/client/dist.next"
  rm -rf "$next"
  cp -R "$PREPARED/client/dist" "$next"
  rm -rf "$CODE_TOP/client/dist"
  mv "$next" "$CODE_TOP/client/dist"
fi

git -C "$CODE_TOP" worktree remove --force "$PREPARED"
rm -f "$PREPARED.ready"
echo "Bascule terminée : $(git -C "$CODE_TOP" rev-parse HEAD)"
