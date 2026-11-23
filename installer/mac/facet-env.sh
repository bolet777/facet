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

export FACET_CODE="${FACET_CODE:-$HOME/Documents/2-DEV/facet}"
export FACET_PORT="${FACET_PORT:-5001}"
export DB_PATH="${DB_PATH:-$FACET_INSTALL_ROOT/data/librairies_scores.db}"
export FACET_CONFIG="${FACET_CONFIG:-$FACET_INSTALL_ROOT/config/scoring_config.json}"
export FACET_LOG_DIR="${FACET_LOG_DIR:-$FACET_INSTALL_ROOT/logs}"
export FACET_VOLUME_CHECK="${FACET_VOLUME_CHECK:-}"
export FACET_PYTHON="${FACET_PYTHON:-$FACET_CODE/venv/bin/python}"
export FACET_HOST="${FACET_HOST:-127.0.0.1}"
export FACET_UI="${FACET_UI:-browser}"
export PYTHONIOENCODING=utf-8