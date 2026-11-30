#!/usr/bin/env bash
# Checks launcher path resolution without a library, a viewer, or personal paths.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/facet-launcher-config.XXXXXX")"
PASS=0
FAIL=0

cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT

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

mkdir -p "$ROOT/data" "$ROOT/config"
# No FACET_CODE: a checkout must detect the repository that holds these scripts.
cat >"$ROOT/install.env" <<EOF
FACET_PORT=5001
EOF

detected="$(
  FACET_INSTALL_ROOT="$ROOT" DB_PATH="/tmp/should-be-ignored" \
    bash -c 'set -euo pipefail; . "$1"; printf "%s" "$FACET_CODE"' _ "$SCRIPT_DIR/facet-env.sh"
)"
_assert "checkout detects FACET_CODE" test "$detected" = "$REPO"

db_default="$(
  FACET_INSTALL_ROOT="$ROOT" DB_PATH="/tmp/should-be-ignored" \
    bash -c 'set -euo pipefail; . "$1"; printf "%s" "$DB_PATH"' _ "$SCRIPT_DIR/facet-env.sh"
)"
_assert "unset DB_PATH uses photo_scores.db" test "$db_default" = "$ROOT/data/photo_scores.db"
_assert "shell DB_PATH is not inherited" test "$db_default" != "/tmp/should-be-ignored"

cat >"$ROOT/install.env" <<EOF
FACET_CODE="/tmp/facet-explicit-clone"
DB_PATH="$ROOT/data/custom.db"
EOF
explicit="$(
  FACET_INSTALL_ROOT="$ROOT" \
    bash -c 'set -euo pipefail; . "$1"; printf "%s\n%s" "$FACET_CODE" "$DB_PATH"' _ "$SCRIPT_DIR/facet-env.sh"
)"
_assert "install.env FACET_CODE wins" test "$(printf '%s' "$explicit" | head -1)" = "/tmp/facet-explicit-clone"
_assert "install.env DB_PATH wins" test "$(printf '%s' "$explicit" | tail -1)" = "$ROOT/data/custom.db"

ALONE="$ROOT/alone"
mkdir -p "$ALONE"
cp "$SCRIPT_DIR/facet-env.sh" "$ALONE/facet-env.sh"
cat >"$ROOT/install.env" <<EOF
FACET_PORT=5001
EOF
set +e
FACET_INSTALL_ROOT="$ROOT" bash -c 'set -euo pipefail; . "$1"' _ "$ALONE/facet-env.sh" >/dev/null 2>"$ROOT/alone.err"
alone_rc=$?
set -e
_assert "copied script without FACET_CODE fails" test "$alone_rc" -ne 0
_lacks() { ! grep -F -q -e "$1" "$2"; }
_assert "failure does not mention a personal home path" _lacks 'Documents/2-DEV/facet' "$ROOT/alone.err"
_assert "script has no personal clone default" _lacks 'Documents/2-DEV/facet' "$SCRIPT_DIR/facet-env.sh"

# Access key: file mode, health header, and no leakage into url/status/logs.
ACCESS="$ROOT/access"
mkdir -p "$ACCESS/data" "$ACCESS/config" "$ACCESS/logs"
touch "$ACCESS/data/empty.db"
printf '{}\n' >"$ACCESS/config/scoring_config.json"
PORT=59123
cat >"$ACCESS/install.env" <<EOF
FACET_CODE="$REPO"
FACET_PORT=$PORT
FACET_PYTHON="/usr/bin/python3"
DB_PATH="$ACCESS/data/empty.db"
FACET_CONFIG="$ACCESS/config/scoring_config.json"
FACET_LOG_DIR="$ACCESS/logs"
FACET_VOLUME_CHECK=""
FACET_UI=webview
EOF

launch() {
  FACET_INSTALL_ROOT="$ACCESS" FACET_LAUNCHER_QUIET=1 FACET_LAUNCHER_NO_OPEN=1 \
    bash "$SCRIPT_DIR/launch-facet.sh" "$@"
}

key_path="$(launch access-key-path)"
_assert "access-key-path is the data file" test "$key_path" = "$ACCESS/data/access.key"
mode="$(stat -f '%Lp' "$key_path")"
_assert "access key mode is 600" test "$mode" = "600"
key="$(tr -d '\r\n' <"$key_path")"
_assert "access key is non-empty" test -n "$key"
url_out="$(launch url)"
_assert "url command hides the key" _lacks "$key" <(printf '%s' "$url_out")
# _lacks reads a file; process substitution is a file. Also check the log.
if [[ -f "$ACCESS/logs/launcher.log" ]]; then
  _assert "launcher.log hides the key" _lacks "$key" "$ACCESS/logs/launcher.log"
else
  _assert "launcher.log not created for path lookup" test ! -f "$ACCESS/logs/launcher.log"
fi

# curl exits 7 as soon as the port refuses the connection; --connect-timeout
# does not retry that. A fixed sleep therefore probes an empty port whenever
# the background interpreter is still starting, and the old bare curl treated
# that same refusal as "the server rejected an anonymous request". Wait until
# this stub is listening, then require the launcher's keyed probe to succeed
# and an anonymous probe to receive HTTP 403.
TRACE="$ROOT/health-trace"
: >"$TRACE"
python3 - <<PY &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
key = open("$key_path", "r", encoding="utf-8").read().strip()
trace = "$TRACE"
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        got = self.headers.get("X-Facet-Access-Key")
        match = got == key
        path_ok = self.path.split("?", 1)[0] == "/health"
        code = 200 if path_ok and match else 403
        with open(trace, "a", encoding="utf-8") as fh:
            fh.write("header=%d match=%d code=%d\n" % (int(got is not None), int(match), code))
        self.send_response(code)
        self.end_headers()
    def log_message(self, fmt, *args):
        return
ThreadingHTTPServer(("127.0.0.1", $PORT), H).serve_forever()
PY
gate_pid=$!
listener_ready=0
for _ in {1..40}; do
  if ! kill -0 "$gate_pid" 2>/dev/null; then
    break
  fi
  if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t >/dev/null 2>&1; then
    listener_ready=1
    break
  fi
  sleep 0.05
done
_assert "stub listens before the health check" test "$listener_ready" -eq 1
_health_diag() {
  local http="000" curl_rc=0 err=""
  http="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 4 \
    -H "X-Facet-Access-Key: $(tr -d '\r\n' <"$key_path")" \
    "http://127.0.0.1:$PORT/health" 2>"$ROOT/curl.err")" || curl_rc=$?
  if [[ -s "$ROOT/curl.err" ]]; then
    err="$(tr '\n' ' ' <"$ROOT/curl.err")"
    err="${err//$key/[key]}"
  fi
  echo "health diag: launcher_exit=${health_rc} retry_curl_exit=${curl_rc} http=${http} key_bytes=${#key} port=${PORT} host=127.0.0.1" >&2
  [[ -n "$err" ]] && echo "health diag: ${err}" >&2
  [[ -s "$TRACE" ]] && echo "health diag: stub $(tail -n 1 "$TRACE")" >&2
}
if [[ "$listener_ready" -eq 1 ]]; then
  health_rc=0
  FACET_INSTALL_ROOT="$ACCESS" bash -c 'set -euo pipefail; . "$1"; . "$2"; _facet_health_ok' \
    _ "$SCRIPT_DIR/facet-env.sh" "$SCRIPT_DIR/facet-process.sh" || health_rc=$?
  if [[ "$health_rc" -ne 0 ]]; then
    _health_diag
  fi
  _assert "health accepts the key header" test "$health_rc" -eq 0
  bare_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 2 \
    "http://127.0.0.1:$PORT/health" || true)"
  _assert "health without the key is refused" test "$bare_code" = "403"
fi
status_out="$(launch status || true)"
_assert "status hides the key" _lacks "$key" <(printf '%s' "$status_out")
kill "$gate_pid" 2>/dev/null || true
wait "$gate_pid" 2>/dev/null || true

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
