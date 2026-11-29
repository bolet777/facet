# shellcheck shell=bash
# Shared harness for the isolated verify-*.sh checks. Dot-source only.
#
# Everything a check creates lives under one mktemp directory with its own HOME.
# Libraries, clones, ports and bundles are temporary: the installed app, the real
# library and ~/.config/facet are never read or written, and port 5001 is never
# used. VL_ROOT is removed on exit, and every library registered through
# vl_register_library has its viewer stopped first.

VL_ROOT="$(mktemp -d "/tmp/${VL_PREFIX:-facet-verify}.XXXXXX")"
export HOME="$VL_ROOT/home"
mkdir -p "$HOME"
unset FACET_INSTALL_ROOT FACET_ACCESS_KEY DB_PATH FACET_CONFIG FACET_CODE FACET_PORT || true
export FACET_LAUNCHER_QUIET=1 FACET_LAUNCHER_NO_OPEN=1
export GIT_AUTHOR_NAME=facet-test GIT_AUTHOR_EMAIL=facet-test@example.com
export GIT_COMMITTER_NAME=facet-test GIT_COMMITTER_EMAIL=facet-test@example.com
export GIT_TERMINAL_PROMPT=0

VL_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VL_PASS=0
VL_FAIL=0
VL_LIBS=()

vl_real_listeners() {
  lsof -nP -iTCP:5001 -sTCP:LISTEN -t 2>/dev/null | sort | tr '\n' ' ' || true
}
VL_REAL_BEFORE="$(vl_real_listeners)"
VL_APP_BEFORE=""
if [[ -f /Applications/Facet.app/Contents/Info.plist ]]; then
  VL_APP_BEFORE="$(stat -f %m /Applications/Facet.app/Contents/Info.plist)"
fi

vl_register_library() { VL_LIBS+=("$1"); }

vl_cleanup() {
  local lib
  for lib in ${VL_LIBS[@]+"${VL_LIBS[@]}"}; do
    if [[ -f "$lib/install.env" ]]; then
      FACET_INSTALL_ROOT="$lib" FACET_LAUNCHER_QUIET=1 \
        bash "$VL_SCRIPT_DIR/launch-facet.sh" stop >/dev/null 2>&1 || true
    fi
  done
  jobs -p | xargs kill 2>/dev/null || true
  rm -rf "$VL_ROOT"
}
trap vl_cleanup EXIT

_assert() {
  local name="$1"
  shift
  if "$@"; then
    echo "OK   $name"
    VL_PASS=$((VL_PASS + 1))
  else
    echo "FAIL $name" >&2
    VL_FAIL=$((VL_FAIL + 1))
  fi
}

# Exit status of a command, without tripping `set -e`.
_status() {
  local want="$1"
  shift
  set +e
  "$@" >/dev/null 2>&1
  local rc=$?
  set -e
  [[ "$rc" -eq "$want" ]]
}

# Same, keeping stdout+stderr in $VL_ROOT/last.out for a following _says.
_status_log() {
  local want="$1"
  shift
  set +e
  "$@" >"$VL_ROOT/last.out" 2>&1
  local rc=$?
  set -e
  [[ "$rc" -eq "$want" ]]
}
_says() { grep -F -q -e "$1" "$VL_ROOT/last.out"; }
_lacks_file() { ! grep -E -q -e "$1" "$2"; }

physical() { (cd "$1" && pwd -P); }

free_port() {
  python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
port = s.getsockname()[1]
s.close()
if port == 5001:
    raise SystemExit(1)
print(port)
PY
}

vl_finish() {
  local real_after
  real_after="$(vl_real_listeners)"
  _assert "installed viewer listener is unchanged" test "$real_after" = "$VL_REAL_BEFORE"
  if [[ -n "$VL_APP_BEFORE" ]]; then
    _assert "installed bundle timestamp is unchanged" \
      test "$(stat -f %m /Applications/Facet.app/Contents/Info.plist)" = "$VL_APP_BEFORE"
  fi
  echo "=== $VL_PASS passed, $VL_FAIL failed ==="
  [[ "$VL_FAIL" -eq 0 ]]
}

# A stand-in viewer that mimics what the real one gives the launcher: it is open
# without FACET_ACCESS_KEY, and answers 403 to a caller without the key when the
# key reached it. /state reports what it actually received and read, so a check
# can tell which database, code and client a restarted instance serves.
vl_write_stub_viewer() {
  cat >"$1/viewer.py" <<'PY'
import json, os, sqlite3, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote

args = sys.argv
port = int(args[args.index("--port") + 1])
host = args[args.index("--host") + 1]
KEY = os.environ.get("FACET_ACCESS_KEY", "")


def read(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return None


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if KEY and self.headers.get("X-Facet-Access-Key") != KEY:
            self.send_response(403)
            self.end_headers()
            return
        body = b"ok"
        if self.path == "/state":
            db = os.environ.get("DB_PATH", "")
            names = None
            try:
                con = sqlite3.connect("file:%s?mode=ro" % quote(db), uri=True)
                names = [row[0] for row in con.execute("SELECT name FROM photos")]
                con.close()
            except Exception:
                names = None
            body = json.dumps({
                "db_path": db,
                "photos": names,
                "version": read("VERSION"),
                "client": read("client/dist/client/browser/index.html"),
                "gated": bool(KEY),
            }).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *log_args):
        return


ThreadingHTTPServer((host, port), Handler).serve_forever()
PY
}

# vl_write_library LIB CODE PORT [DB_PATH_VALUE]
# DB_PATH_VALUE, when given, is written verbatim; otherwise the launcher default applies.
vl_write_library() {
  local lib="$1" code="$2" port="$3" dbline="${4:-}"
  mkdir -p "$lib/data" "$lib/config" "$lib/logs"
  printf '{}\n' >"$lib/config/scoring_config.json"
  {
    printf 'FACET_INSTALL_ROOT="%s"\n' "$lib"
    printf 'FACET_CODE="%s"\n' "$code"
    printf 'FACET_PORT=%s\n' "$port"
    printf 'FACET_HOST=127.0.0.1\n'
    [[ -z "$dbline" ]] || printf 'DB_PATH="%s"\n' "$dbline"
    printf 'FACET_PYTHON="%s"\n' "$(command -v python3)"
    printf 'FACET_UI=webview\n'
    printf 'FACET_READY_MAX_SEC=20\n'
  } >"$lib/install.env"
  chmod 600 "$lib/install.env"
  vl_register_library "$lib"
}

# vl_make_db FILE NAME...  creates a SQLite database whose photos table holds NAME...
vl_make_db() {
  local file="$1"
  shift
  mkdir -p "$(dirname "$file")"
  python3 - "$file" "$@" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE photos (name TEXT)")
con.executemany("INSERT INTO photos VALUES (?)", [(n,) for n in sys.argv[2:]])
con.commit()
con.close()
PY
}

vl_server_pid() {
  lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | head -1 || true
}

# vl_state_field PORT KEY  -> a field of /state, fetched with the library's own key file
vl_state_field() {
  local port="$1" key="$2" lib="$3" secret
  secret="$(tr -d '\r\n' <"$lib/data/access.key")"
  curl -sf --connect-timeout 2 --max-time 4 -H "X-Facet-Access-Key: $secret" \
    "http://127.0.0.1:${port}/state" |
    python3 -c 'import json, sys; v = json.load(sys.stdin)[sys.argv[1]]; print(json.dumps(v) if isinstance(v, (list, dict)) else ("" if v is None else v))' "$key"
}
