#!/usr/bin/env bash
# Vérification optionnelle de la bibliothèque réelle (install.env local).
# Ne fait pas partie des tests génériques réutilisables entre installations.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export FACET_LAUNCHER_QUIET=1
export FACET_LAUNCHER_NO_OPEN=1
# shellcheck source=facet-env.sh
. "$SCRIPT_DIR/facet-env.sh"

MIN_PHOTOS="${1:-${FACET_VERIFY_MIN_PHOTOS:-1}}"
if [[ ! -f "$DB_PATH" ]]; then
  echo "FAIL: DB introuvable: $DB_PATH" >&2
  exit 1
fi

count="$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM photos;" 2>/dev/null || echo 0)"
echo "Bibliothèque: $DB_PATH"
echo "Photos (sqlite): $count (seuil: $MIN_PHOTOS)"
if [[ "$count" -lt "$MIN_PHOTOS" ]]; then
  echo "FAIL: nombre de photos insuffisant" >&2
  exit 1
fi

live_pid="$(lsof -nP -iTCP:"$FACET_PORT" -sTCP:LISTEN -t 2>/dev/null | head -1)"
if [[ -n "$live_pid" ]]; then
  live_db="$(ps eww -p "$live_pid" 2>/dev/null | tr ' ' '\n' | sed -n 's/^DB_PATH=//p' | head -1)"
  if [[ "$live_db" != "$DB_PATH" ]]; then
    echo "FAIL: viewer actif sur autre DB: $live_db" >&2
    exit 1
  fi
  echo "Viewer actif (pid=$live_pid) → même DB"
fi

echo "OK   bibliothèque représentative ($count photos)"