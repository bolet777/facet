#!/usr/bin/env bash
# Tests ciblés FACET_UI=webview (pas d'ouverture navigateur système).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export FACET_LAUNCHER_QUIET=1
export FACET_LAUNCHER_NO_OPEN=1
export FACET_UI=webview
# shellcheck source=facet-env.sh
. "$SCRIPT_DIR/facet-env.sh"

PASS=0
FAIL=0
_assert() {
  local name="$1"
  shift
  if "$@"; then echo "OK   $name"; PASS=$((PASS+1)); else echo "FAIL $name"; FAIL=$((FAIL+1)); fi
}

LOG="$FACET_LOG_DIR/launcher.log"
log_tail="$(wc -l <"$LOG" 2>/dev/null || echo 0)"

"$SCRIPT_DIR/launch-facet.sh" stop >/dev/null 2>&1 || true
sleep 1

_assert "ui mode" test "$("$SCRIPT_DIR/launch-facet.sh" ui)" = "webview"
_assert "url mode" grep -qE '^http://127\.0\.0\.1:[0-9]+$' <<<"$("$SCRIPT_DIR/launch-facet.sh" url)"

FACET_UI=webview "$SCRIPT_DIR/launch-facet.sh" run >/dev/null 2>&1 &
sleep 18
_assert "server active" "$SCRIPT_DIR/launch-facet.sh" status

FACET_UI=webview "$SCRIPT_DIR/launch-facet.sh" open >/dev/null 2>&1
new_lines="$(tail -n +"$((log_tail + 1))" "$LOG" 2>/dev/null || true)"
_assert "open logs webview" grep -q 'open: webview' <<<"$new_lines"

"$SCRIPT_DIR/launch-facet.sh" stop >/dev/null 2>&1 || true
sleep 1
set +e
"$SCRIPT_DIR/launch-facet.sh" status >/dev/null 2>&1
inactive=$?
set -e
_assert "inactive after stop" test "$inactive" -ne 0

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]