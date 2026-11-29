#!/usr/bin/env bash
# WKWebView de test contre la vraie barrière d'accès, sur une bibliothèque fictive.
# Ne lance pas l'application installée et n'appelle pas son lanceur.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ROOT="$(mktemp -d /tmp/facet-access-repro.XXXXXX)"
export HOME="$ROOT/home"
mkdir -p "$HOME"
unset FACET_INSTALL_ROOT FACET_ACCESS_KEY DB_PATH FACET_CONFIG FACET_CODE || true

APP="$ROOT/Facet.app"
KEY="$ROOT/library/data/access.key"
TRACE="$ROOT/trace.txt"
SERVER_PID=""
APP_PID=""

cleanup() {
  [[ -n "$APP_PID" ]] && kill "$APP_PID" 2>/dev/null || true
  [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true
  wait "$APP_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  rm -rf "$ROOT"
}
trap cleanup EXIT

case "$APP" in
  /Applications/*|"$HOME/Applications"/*) echo "destination refusée" >&2; exit 2 ;;
esac

mkdir -p "$ROOT/library/data" "$ROOT/library/config"
python3 - "$KEY" <<'PY'
import os, secrets, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, secrets.token_urlsafe(32).encode())
os.close(fd)
PY
python3 - "$ROOT/library/data/library.db" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE photos (name TEXT)")
con.execute("INSERT INTO photos VALUES ('kept')")
con.commit()
PY
printf '{}\n' >"$ROOT/library/config/scoring_config.json"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

cat >"$ROOT/gate.py" <<'PY'
import os
from starlette.applications import Starlette
from starlette.responses import HTMLResponse, Response
from starlette.routing import Route
import uvicorn
from api.access_key import AccessKeyGate

key = open(os.environ["KEY_FILE"], encoding="utf-8").read().strip()
trace = os.environ["TRACE"]

def note(path, status):
    with open(trace, "a", encoding="utf-8") as fh:
        fh.write(f"{status} {path}\n")

async def gallery(_request):
    html = "<!doctype html><title>Facet</title><p id='facet-gallery'>galerie-test</p><img src='/gallery-ok.png' alt=''>"
    return HTMLResponse(html)

async def pixel(_request):
    return Response(b"ok", media_type="image/png")

class TracingGate:
    def __init__(self):
        self.inner = AccessKeyGate(
            Starlette(routes=[Route("/", gallery), Route("/gallery-ok.png", pixel)]),
            key,
        )

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.inner(scope, receive, send)
            return
        path = scope.get("path", "")

        async def send_wrapper(message):
            if message["type"] == "http.response.start":
                note(path, message["status"])
            await send(message)

        await self.inner(scope, receive, send_wrapper)

uvicorn.run(TracingGate(), host="127.0.0.1", port=int(os.environ["PORT"]), access_log=False, log_level="error")
PY

PYTHON="$REPO/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON="$(command -v python3)"
KEY_FILE="$KEY" TRACE="$TRACE" PORT="$PORT" PYTHONPATH="$REPO" \
  "$PYTHON" "$ROOT/gate.py" >"$ROOT/gate.out" 2>"$ROOT/gate.err" &
SERVER_PID=$!
ready=0
for _ in $(seq 1 50); do
  if python3 - "$PORT" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.2)
s.close()
PY
  then
    ready=1
    break
  fi
  sleep 0.1
done
if [[ "$ready" -ne 1 ]]; then
  echo "Le serveur de test n'a pas démarré." >&2
  cat "$ROOT/gate.err" >&2
  exit 1
fi

python3 - "$PORT" "$KEY" <<'PY'
import sys, urllib.error, urllib.request
port, key_path = sys.argv[1], sys.argv[2]
key = open(key_path, encoding="utf-8").read().strip()
base = f"http://127.0.0.1:{port}/"

def status(headers=None):
    req = urllib.request.Request(base, headers=headers or {})
    try:
        with urllib.request.urlopen(req) as res:
            return res.status
    except urllib.error.HTTPError as exc:
        return exc.code

bare = status()
headed = status({"X-Facet-Access-Key": key})
cookie = status({"Cookie": f"facet_access={key}"})
if (bare, headed, cookie) != (403, 200, 200):
    raise SystemExit(f"status {bare} {headed} {cookie}")
PY
echo "OK   gate refuses anonymous and accepts header or cookie"

before="$(python3 -c 'print(open("'"$KEY"'","rb").read().hex())')"

launch_app() {
  local bare="$1"
  local err="$2"
  if [[ "$bare" == "1" ]]; then
    FACET_ACCESS_REPRO=1 FACET_ACCESS_REPRO_PORT="$PORT" FACET_ACCESS_REPRO_BARE=1 \
      HOME="$HOME" "$APP/Contents/MacOS/Facet" >"$ROOT/app-bare.out" 2>"$err" &
  else
    FACET_ACCESS_REPRO=1 FACET_ACCESS_REPRO_PORT="$PORT" FACET_ACCESS_REPRO_KEY_FILE="$KEY" \
      HOME="$HOME" "$APP/Contents/MacOS/Facet" >"$ROOT/app.out" 2>"$err" &
  fi
  APP_PID=$!
}

echo "Build test bundle"
FACET_BUNDLE_ID="ca.bolet777.facet.viewer.accessrepro" \
  bash "$SCRIPT_DIR/build-facet-app.sh" "$APP" >"$ROOT/build.log"
id="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
[[ "$id" == "ca.bolet777.facet.viewer.accessrepro" ]]

: >"$TRACE"
launch_app 1 "$ROOT/app-bare.err"
deadline=$((SECONDS + 20))
while (( SECONDS < deadline )); do
  grep -q '^403 /$' "$TRACE" && break
  sleep 0.2
done
kill "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
APP_PID=""
grep -q '^403 /$' "$TRACE"
echo "OK   webview without a key is refused"
! grep -q 'galerie-ok' "$TRACE"

: >"$TRACE"
launch_app 0 "$ROOT/app.err"
deadline=$((SECONDS + 20))
while (( SECONDS < deadline )); do
  grep -q '^200 /gallery-ok.png$' "$TRACE" && break
  sleep 0.2
done
kill "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
APP_PID=""
grep -q '^303 /api/access$' "$TRACE"
grep -q '^200 /$' "$TRACE"
grep -q '^200 /gallery-ok.png$' "$TRACE"
echo "OK   webview reaches the gallery through /api/access"

python3 - "$KEY" "$before" "$TRACE" "$ROOT/gate.out" "$ROOT/gate.err" "$ROOT/app.out" "$ROOT/app.err" "$ROOT/app-bare.out" "$ROOT/app-bare.err" <<'PY'
import os, sys
key = open(sys.argv[1], encoding="utf-8").read().strip()
before = sys.argv[2]
current = open(sys.argv[1], "rb").read().hex()
if current != before:
    raise SystemExit("key bytes changed")
mode = oct(os.stat(sys.argv[1]).st_mode & 0o777)
if mode != "0o600":
    raise SystemExit(f"mode {mode}")
for path in sys.argv[3:]:
    if key and key in open(path, encoding="utf-8", errors="replace").read():
        raise SystemExit(f"leak in {os.path.basename(path)}")
PY
echo "OK   key unchanged, mode 600, absent from logs"
echo "WKWebView access repro passed"
