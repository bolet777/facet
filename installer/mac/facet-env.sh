# shellcheck shell=bash
# Shared paths for Facet macOS launchers. Dot-source only.

if [[ -n "${FACET_ENV_LOADED:-}" ]]; then
  return 0 2>/dev/null || exit 0
fi
FACET_ENV_LOADED=1

_facet_source_if_exists() {
  local f="$1"
  [[ -f "$f" ]] || return 1
  # shellcheck source=/dev/null
  . "$f"
  return 0
}

if [[ -n "${FACET_INSTALL_ROOT:-}" ]]; then
  FACET_INSTALL_ROOT="${FACET_INSTALL_ROOT%/}"
  _facet_source_if_exists "$FACET_INSTALL_ROOT/install.env" || true
elif _facet_source_if_exists "${HOME}/.config/facet/install.env"; then
  :
fi

if [[ -z "${FACET_INSTALL_ROOT:-}" ]]; then
  echo "Facet: définissez FACET_INSTALL_ROOT dans ~/.config/facet/install.env" >&2
  echo "  (voir installer/mac/install.env.example)" >&2
  exit 1
fi

FACET_INSTALL_ROOT="${FACET_INSTALL_ROOT%/}"
_facet_source_if_exists "$FACET_INSTALL_ROOT/install.env" || true

_facet_install_env_defines() {
  local key="$1"
  local file="$FACET_INSTALL_ROOT/install.env"
  [[ -f "$file" ]] && grep -q "^${key}=" "$file"
}

# Chemins bibliothèque : install.env prime ; sinon défauts sous FACET_INSTALL_ROOT.
# Ne pas hériter DB_PATH/FACET_CONFIG du shell (tests, sessions Cursor, etc.).
if ! _facet_install_env_defines DB_PATH; then
  unset DB_PATH
fi
if ! _facet_install_env_defines FACET_CONFIG; then
  unset FACET_CONFIG
fi

# Clone : install.env, sinon le dépôt qui contient ce script (installer/mac/ ou
# un lien vers lui). Le bundle copié dans Facet.app n'a pas le dépôt à côté :
# FACET_CODE doit alors être écrit dans install.env.
if [[ -z "${FACET_CODE:-}" ]]; then
  _facet_env_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  _facet_repo="$(cd "$_facet_env_dir/../.." 2>/dev/null && pwd -P || true)"
  if [[ -n "$_facet_repo" && -f "$_facet_repo/facet.py" && -f "$_facet_repo/viewer.py" ]]; then
    FACET_CODE="$_facet_repo"
  else
    echo "Facet: définissez FACET_CODE dans install.env (chemin du clone)." >&2
    echo "  (voir installer/mac/install.env.example)" >&2
    exit 1
  fi
  unset _facet_env_dir _facet_repo
fi

export FACET_CODE
export FACET_PORT="${FACET_PORT:-5001}"
# Nouveau dossier : photo_scores.db. Une bibliothèque déjà créée sous l'ancien
# nom par défaut doit fixer DB_PATH dans install.env (le fichier n'est pas renommé).
export DB_PATH="${DB_PATH:-$FACET_INSTALL_ROOT/data/photo_scores.db}"
export FACET_CONFIG="${FACET_CONFIG:-$FACET_INSTALL_ROOT/config/scoring_config.json}"
export FACET_LOG_DIR="${FACET_LOG_DIR:-$FACET_INSTALL_ROOT/logs}"
export FACET_VOLUME_CHECK="${FACET_VOLUME_CHECK:-}"
export FACET_PYTHON="${FACET_PYTHON:-$FACET_CODE/venv/bin/python}"
export FACET_HOST="${FACET_HOST:-127.0.0.1}"
export FACET_UI="${FACET_UI:-browser}"
export PYTHONIOENCODING=utf-8