#!/usr/bin/env bash
# Tests lanceur en sandbox /tmp (ne touche pas au volume Photos ni à la DB utilisateur).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
ROOT="/tmp/facet-launcher-isolated-$$"
PORT=58997
export FACET_LAUNCHER_QUIET=1
export FACET_LAUNCHER_NO_OPEN=1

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

_cleanup() {
  "$ROOT/launch-facet.sh" stop >/dev/null 2>&1 || true
  pkill -f "viewer.py --production --host 127.0.0.1 --port $PORT" 2>/dev/null || true
  rm -rf "$ROOT"
}
trap _cleanup EXIT

mkdir -p "$ROOT/config" "$ROOT/data" "$ROOT/logs"
cp "$REPO/config/scoring_config.default.json" "$ROOT/config/scoring_config.json"
"$REPO/venv/bin/python" "$REPO/database.py" --db "$ROOT/data/test.db" >/dev/null

cat >"$ROOT/install.env" <<EOF
FACET_CODE="$REPO"
FACET_PORT=$PORT
DB_PATH="$ROOT/data/test.db"
FACET_CONFIG="$ROOT/config/scoring_config.json"
FACET_LOG_DIR="$ROOT/logs"
FACET_VOLUME_CHECK=""
FACET_READY_MAX_SEC=60
FACET_START_LOCK_WAIT=15
EOF

export FACET_INSTALL_ROOT="$ROOT"
ln -sf "$SCRIPT_DIR/launch-facet.sh" "$ROOT/launch-facet.sh"
ln -sf "$SCRIPT_DIR/facet-env.sh" "$ROOT/facet-env.sh"
ln -sf "$SCRIPT_DIR/facet-process.sh" "$ROOT/facet-process.sh"

_launch() {
  FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" "$@" 2>/dev/null
}

echo "=== Facet launcher isolated ($ROOT) ==="

# PID périmé après arrêt brutal
echo "pid=999999" >"$ROOT/data/facet-viewer.launch"
echo "port=$PORT" >>"$ROOT/data/facet-viewer.launch"
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" status >/dev/null 2>&1 || true
_assert "stale launch file cleared on status" test ! -f "$ROOT/data/facet-viewer.launch"

# Volume absent
mkdir -p "$ROOT/missing-volume-test"
VOL="$ROOT/missing-volume-test"
rmdir "$VOL" 2>/dev/null || rm -rf "$VOL"
grep -q '^FACET_VOLUME_CHECK=' "$ROOT/install.env" && sed -i '' '/^FACET_VOLUME_CHECK=/d' "$ROOT/install.env" || true
echo "FACET_VOLUME_CHECK=\"$VOL/not-mounted\"" >>"$ROOT/install.env"
set +e
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1
vol_rc=$?
set -e
_assert "volume missing blocks start" test "$vol_rc" -ne 0
sed -i '' '/^FACET_VOLUME_CHECK=/d' "$ROOT/install.env"
echo 'FACET_VOLUME_CHECK=""' >>"$ROOT/install.env"

# Échec démarrage (délai court)
echo 'FACET_PYTHON="/usr/bin/false"' >>"$ROOT/install.env"
echo 'FACET_READY_MAX_SEC=3' >>"$ROOT/install.env"
set +e
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1
fail_rc=$?
set -e
_assert "failed start exits non-zero" test "$fail_rc" -ne 0
_assert "failed start leaves no launch file" test ! -f "$ROOT/data/facet-viewer.launch"
sed -i '' '/^FACET_PYTHON=/d' "$ROOT/install.env"
sed -i '' '/^FACET_READY_MAX_SEC=3/d' "$ROOT/install.env"
echo 'FACET_READY_MAX_SEC=60' >>"$ROOT/install.env"

# Identité différente : autre service sur le port
python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 &
hspid=$!
sleep 1
set +e
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1
blocked_rc=$?
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" stop >/dev/null 2>&1
stop_foreign=$?
set -e
kill "$hspid" 2>/dev/null || true
wait "$hspid" 2>/dev/null || true
_assert "foreign port blocks facet start" test "$blocked_rc" -ne 0
_assert "stop refuses foreign port occupier" test "$stop_foreign" -ne 0

# Lancements rapprochés → un seul serveur
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1 &
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1 &
wait
sleep 8
listener_count="$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | wc -l | tr -d ' ')"
_assert "concurrent launch single listener" test "${listener_count:-0}" -le 2

# status sans adoption
if [[ -f "$ROOT/data/facet-viewer.launch" ]]; then
  rm -f "$ROOT/data/facet-viewer.launch"
fi
status_out="$(FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" status 2>/dev/null || true)"
_assert "status sees server without launch file" grep -q "session non enregistrée" <<<"$status_out"
_assert "status does not create launch file" test ! -f "$ROOT/data/facet-viewer.launch"

# Viewer conforme mais install.env différent → stop refusé
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" stop >/dev/null 2>&1 || true
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1 &
wait
sleep 10
ALT="$ROOT-alt"
mkdir -p "$ALT/data" "$ALT/config" "$ALT/logs"
cp "$ROOT/config/scoring_config.json" "$ALT/config/"
cp "$ROOT/install.env" "$ALT/install.env"
touch "$ALT/data/other.db"
sed -i '' "s|^DB_PATH=.*|DB_PATH=\"$ALT/data/other.db\"|" "$ALT/install.env"
set +e
FACET_INSTALL_ROOT="$ALT" "$ROOT/launch-facet.sh" stop >/dev/null 2>&1
wrong_stop=$?
set -e
_assert "stop refuses different library identity" test "$wrong_stop" -ne 0
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" stop >/dev/null 2>&1 || true
sleep 2
set +e
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" status >/dev/null 2>&1
inactive_rc=$?
set -e
_assert "inactive after stop" test "$inactive_rc" -ne 0

# Signal type Cmd+Q sur mode app (SIGTERM au wrapper bash)
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" app >/dev/null 2>&1 &
app_pid=$!
sleep 12
kill -TERM "$app_pid" 2>/dev/null || true
sleep 3
set +e
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" status >/dev/null 2>&1
after_term_rc=$?
set -e
_assert "app SIGTERM stops server" test "$after_term_rc" -ne 0

# Verrou orphelin après kill brutal du lanceur
LOCKDIR="$ROOT/data/facet-start.lock.d"
mkdir -p "$LOCKDIR"
echo 999998 >"$LOCKDIR/owner.pid"
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" run >/dev/null 2>&1 &
wait
sleep 8
_assert "stale start lock recovered" test ! -d "$LOCKDIR" || test -f "$ROOT/data/facet-viewer.launch"
FACET_INSTALL_ROOT="$ROOT" "$ROOT/launch-facet.sh" stop >/dev/null 2>&1 || true

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]