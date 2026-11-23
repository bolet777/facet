#!/usr/bin/env bash
# Tests manuels automatisés du lanceur (nécessite install.env valide).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export FACET_LAUNCHER_QUIET=1
export FACET_LAUNCHER_NO_OPEN=1
# shellcheck source=facet-env.sh
. "$SCRIPT_DIR/facet-env.sh"
EXPECTED_DB="$DB_PATH"

PASS=0
FAIL=0

_assert() {
  local name="$1"
  shift
  if "$@"; then
    echo "OK   $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name"
    FAIL=$((FAIL + 1))
  fi
}

_launch() {
  "$SCRIPT_DIR/launch-facet.sh" "$@" >/dev/null 2>&1
}

_stop() {
  "$SCRIPT_DIR/launch-facet.sh" stop >/dev/null 2>&1 || true
}

echo "=== Facet launcher verify ==="

_stop
sleep 1

_assert "status inactive after stop" bash -c "! $SCRIPT_DIR/launch-facet.sh status"

_launch run &
sleep 20
_assert "active after start" bash -c "$SCRIPT_DIR/launch-facet.sh status"

# Doit ignorer une DB_PATH polluée dans le shell parent
DB_PATH=/tmp/x.db _launch run &
sleep 20
_assert "second start reuses single server" bash -c "$SCRIPT_DIR/launch-facet.sh status"

VPID="$("$SCRIPT_DIR/launch-facet.sh" status 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2)"
if [[ -n "$VPID" ]]; then
  _assert "pid identity" bash -c "kill -0 $VPID"
  live_db="$(ps eww -p "$VPID" 2>/dev/null | tr ' ' '\n' | sed -n 's/^DB_PATH=//p' | head -1)"
  _assert "viewer DB_PATH is library" test "$live_db" = "$EXPECTED_DB"
  lib_count="$(sqlite3 "$EXPECTED_DB" "SELECT COUNT(*) FROM photos;" 2>/dev/null || echo 0)"
  _assert "library photo count representative" test "$lib_count" -ge 1000
fi

DB_PATH=/tmp/x.db "$SCRIPT_DIR/launch-facet.sh" open >/dev/null 2>&1
_assert "open mode works under polluted env" bash -c "$SCRIPT_DIR/launch-facet.sh status"

_stop
sleep 2
_assert "stopped cleanly" bash -c "! $SCRIPT_DIR/launch-facet.sh status"

_stop
sleep 1
python3 -m http.server "$FACET_PORT" --bind 127.0.0.1 &
hspid=$!
sleep 1
set +e
"$SCRIPT_DIR/launch-facet.sh" run >/dev/null 2>&1
blocked=$?
set -e
kill "$hspid" 2>/dev/null
wait "$hspid" 2>/dev/null || true
_assert "port blocked rejects start" test "$blocked" -ne 0

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]