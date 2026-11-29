#!/usr/bin/env bash
# La mise à jour d'un clone temporaire ne touche pas une instance encore active.
# Ne lit pas ~/.config/facet et n'arrête pas le viewer du port 5001.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(mktemp -d /tmp/facet-update-guard.XXXXXX)"
export HOME="$ROOT/home"
mkdir -p "$HOME"
unset FACET_INSTALL_ROOT FACET_ACCESS_KEY DB_PATH FACET_CONFIG FACET_CODE FACET_PORT || true
export FACET_LAUNCHER_QUIET=1 FACET_LAUNCHER_NO_OPEN=1
export GIT_AUTHOR_NAME=facet-test GIT_AUTHOR_EMAIL=facet-test@example.com
export GIT_COMMITTER_NAME=facet-test GIT_COMMITTER_EMAIL=facet-test@example.com
export GIT_TERMINAL_PROMPT=0

PASS=0
FAIL=0
FOREIGN_PID=""
LIB=""
LIB2=""

real_listeners() {
  lsof -nP -iTCP:5001 -sTCP:LISTEN -t 2>/dev/null | sort | tr '\n' ' ' || true
}
REAL_BEFORE="$(real_listeners)"
APP_BEFORE=""
if [[ -f /Applications/Facet.app/Contents/Info.plist ]]; then
  APP_BEFORE="$(stat -f %m /Applications/Facet.app/Contents/Info.plist)"
fi

cleanup() {
  if [[ -n "$LIB" && -f "$LIB/install.env" ]]; then
    FACET_INSTALL_ROOT="$LIB" FACET_LAUNCHER_QUIET=1 \
      bash "$SCRIPT_DIR/launch-facet.sh" stop >/dev/null 2>&1 || true
  fi
  if [[ -n "$LIB2" && -f "$LIB2/install.env" ]]; then
    FACET_INSTALL_ROOT="$LIB2" FACET_LAUNCHER_QUIET=1 \
      bash "$SCRIPT_DIR/launch-facet.sh" stop >/dev/null 2>&1 || true
  fi
  if [[ -n "$FOREIGN_PID" ]]; then
    kill "$FOREIGN_PID" 2>/dev/null || true
    wait "$FOREIGN_PID" 2>/dev/null || true
  fi
  rm -rf "$ROOT"
}
trap cleanup EXIT

_assert() {
  local name="$1"
  shift
  if "$@"; then
    echo "OK   $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name" >&2
    FAIL=$((FAIL + 1))
  fi
}

_status() {
  local want="$1"
  shift
  set +e
  "$@" >/dev/null 2>&1
  local rc=$?
  set -e
  [[ "$rc" -eq "$want" ]]
}

_lacks_file() {
  local needle="$1" file="$2"
  ! grep -E -q -e "$needle" "$file"
}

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

write_library() {
  local lib="$1" code="$2" port="$3"
  mkdir -p "$lib/data" "$lib/config" "$lib/logs"
  python3 - "$lib/data/library.db" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE IF NOT EXISTS photos (name TEXT)")
con.commit()
PY
  printf '{}\n' >"$lib/config/scoring_config.json"
  cat >"$lib/install.env" <<EOF
FACET_INSTALL_ROOT="$lib"
FACET_CODE="$code"
FACET_PORT=$port
FACET_HOST=127.0.0.1
DB_PATH="$lib/data/library.db"
FACET_CONFIG="$lib/config/scoring_config.json"
FACET_PYTHON="$PY"
FACET_LOG_DIR="$lib/logs"
FACET_VOLUME_CHECK=
FACET_UI=webview
FACET_READY_MAX_SEC=20
EOF
  chmod 600 "$lib/install.env"
}

mkdir -p "$ROOT/code"
CODE="$(physical "$ROOT/code")"
git -C "$CODE" init -q
git -C "$CODE" symbolic-ref HEAD refs/heads/master
cat >"$CODE/viewer.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

args = sys.argv
port = int(args[args.index("--port") + 1])
host = args[args.index("--host") + 1]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, fmt, *log_args):
        return

ThreadingHTTPServer((host, port), Handler).serve_forever()
PY
printf 'base\n' >"$CODE/README"
git -C "$CODE" add viewer.py README
git -C "$CODE" commit -q -m base
git init -q --bare "$ROOT/remote.git"
git -C "$CODE" remote add upstream "$ROOT/remote.git"
git -C "$CODE" push -q upstream master
BASE="$(git -C "$CODE" rev-parse HEAD)"
git clone -q "$ROOT/remote.git" "$ROOT/code-foreign"

PORT="$(free_port)"
LIB="$ROOT/library"
PY="$(command -v python3)"
write_library "$LIB" "$CODE" "$PORT"
_assert "temporary port is not the installed viewer" test "$PORT" != 5001

FACET_INSTALL_ROOT="$LIB" bash "$SCRIPT_DIR/launch-facet.sh" run
server_pid() { lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null | head -1 || true; }
health() { curl -sf --connect-timeout 2 --max-time 4 "http://127.0.0.1:${PORT}/health" >/dev/null; }
PID="$(server_pid)"
_assert "temporary viewer is up" health
_assert "temporary viewer has a pid" test -n "$PID"

printf 'local\n' >"$CODE/local-note.txt"
_assert "dirty tree is refused" _status 2 \
  bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE" --dest "$ROOT/wt-dirty" --verify-cmd "true"
_assert "dirty refusal creates no worktree" test ! -e "$ROOT/wt-dirty"
_assert "dirty refusal keeps the server" test "$(server_pid)" = "$PID"
_assert "dirty refusal keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
rm -f "$CODE/local-note.txt"

_assert "worktree inside the clone is refused" _status 1 \
  bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE" --dest "$CODE/nested" --verify-cmd "true"
_assert "inside-clone refusal creates nothing" test ! -e "$CODE/nested"
_assert "inside-clone refusal keeps the server" test "$(server_pid)" = "$PID"

git clone -q "$ROOT/remote.git" "$ROOT/side"
printf 'from-the-update\n' >"$ROOT/side/marker.txt"
git -C "$ROOT/side" add marker.txt
git -C "$ROOT/side" commit -q -m update
git -C "$ROOT/side" push -q origin master:master
TARGET="$(git -C "$ROOT/side" rev-parse HEAD)"

_assert "failed verification is refused" _status 1 \
  bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE" --dest "$ROOT/wt-bad" --verify-cmd "exit 1"
_assert "failed verification removes the worktree" test ! -e "$ROOT/wt-bad"
_assert "failed verification keeps the server" test "$(server_pid)" = "$PID"
_assert "failed verification keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
_assert "failed verification does not publish the new file" test ! -f "$CODE/marker.txt"

mkdir -p "$ROOT/side/client"
printf '{}\n' >"$ROOT/side/client/package.json"
git -C "$ROOT/side" add client/package.json
git -C "$ROOT/side" commit -q -m client
git -C "$ROOT/side" push -q origin master:master
CLIENT_SHA="$(git -C "$ROOT/side" rev-parse HEAD)"
git -C "$CODE" fetch -q upstream master
_assert "fetch of the client commit keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
FACET_UPDATE_FAILPOINT=client-build _assert "client build failure is refused" _status 1 \
  bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE" --dest "$ROOT/wt-build" \
    --commit "$CLIENT_SHA" --verify-cmd "test -f client/package.json"
_assert "client build failure removes the worktree" test ! -e "$ROOT/wt-build"
_assert "client build failure keeps the server" test "$(server_pid)" = "$PID"
_assert "client build failure keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
_assert "client build failure does not copy package.json" test ! -e "$CODE/client/package.json"

# The switchable candidate is the parent of the client commit: marker.txt, no client build.
bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE" --dest "$ROOT/wt-ok" \
  --commit "$TARGET" --verify-cmd "test -f marker.txt" >/dev/null
_assert "prepared worktree exists" test -f "$ROOT/wt-ok/marker.txt"
_assert "prepare leaves the live tree clean" test -z "$(git -C "$CODE" status --porcelain)"
_assert "prepare keeps the server" test "$(server_pid)" = "$PID"
_assert "prepare keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
_assert "prepare does not publish marker.txt" test ! -f "$CODE/marker.txt"

git clone -q "$ROOT/remote.git" "$ROOT/orphan"
git -C "$ROOT/orphan" checkout -q --orphan unrelated
git -C "$ROOT/orphan" rm -q -rf . >/dev/null
printf 'unrelated\n' >"$ROOT/orphan/README"
git -C "$ROOT/orphan" add README
git -C "$ROOT/orphan" commit -q -m unrelated
git -C "$ROOT/orphan" push -q origin HEAD:refs/heads/side
ORPHAN="$(git -C "$ROOT/orphan" rev-parse HEAD)"
git -C "$CODE" fetch -q upstream side
_assert "fetch while serving keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
_assert "an unrelated history cannot be integrated" _status 1 \
  bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE" --dest "$ROOT/wt-orphan" \
    --commit "$ORPHAN" --verify-cmd "test -f README"
_assert "unrelated history leaves no worktree" test ! -e "$ROOT/wt-orphan"
_assert "unrelated history keeps the server" test "$(server_pid)" = "$PID"
_assert "unrelated history keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"

printf 'again\n' >"$CODE/local-note.txt"
_assert "switch refuses local modifications" _status 2 \
  bash "$SCRIPT_DIR/switch-update.sh" --code "$CODE" --prepared "$ROOT/wt-ok" --root "$LIB"
_assert "refused switch keeps the server" test "$(server_pid)" = "$PID"
_assert "refused switch keeps HEAD" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
rm -f "$CODE/local-note.txt"

FACET_UPDATE_FAILPOINT=after-stop _assert "stop failpoint exits before the merge" _status 1 \
  bash "$SCRIPT_DIR/switch-update.sh" --code "$CODE" --prepared "$ROOT/wt-ok" --root "$LIB"
_assert "failpoint leaves HEAD unchanged" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
_assert "failpoint leaves the prepared worktree" test -f "$ROOT/wt-ok/marker.txt"
_assert "failpoint stops the temporary viewer" test -z "$(server_pid)"
_assert "the launcher refuses to start while the switch is unfinished" _status 1 \
  env FACET_INSTALL_ROOT="$LIB" bash "$SCRIPT_DIR/launch-facet.sh" run
_assert "refused start launched nothing" test -z "$(server_pid)"
_assert "the unfinished switch is annulled explicitly" _status 0 \
  bash "$SCRIPT_DIR/switch-update.sh" --code "$CODE" --root "$LIB" --rollback
FACET_INSTALL_ROOT="$LIB" bash "$SCRIPT_DIR/launch-facet.sh" run
_assert "old code serves again after the interrupted switch" health
_assert "relaunch is still the old commit" test "$(git -C "$CODE" rev-parse HEAD)" = "$BASE"
PID="$(server_pid)"

bash "$SCRIPT_DIR/switch-update.sh" --code "$CODE" --prepared "$ROOT/wt-ok" --root "$LIB" >/dev/null
_assert "switch fast-forwards" test "$(git -C "$CODE" rev-parse HEAD)" = "$TARGET"
_assert "switch publishes marker.txt" test -f "$CODE/marker.txt"
_assert "switch removes the worktree" test ! -d "$ROOT/wt-ok"
_assert "switch stops the temporary viewer" test -z "$(server_pid)"
_assert "live tree stays clean" test -z "$(git -C "$CODE" status --porcelain)"
_assert "switch stops before the later client commit" test ! -e "$CODE/client/package.json"

PORT2="$(free_port)"
LIB2="$ROOT/library-foreign"
CODE2="$(physical "$ROOT/code-foreign")"
write_library "$LIB2" "$CODE2" "$PORT2"
git -C "$CODE2" fetch -q origin master
# A preparation made before the served clone gained a commit of its own no longer descends from it.
bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE2" --dest "$ROOT/wt-stale" \
  --commit "$TARGET" --verify-cmd "test -f marker.txt" >/dev/null
printf 'local\n' >"$CODE2/local-fork.txt"
git -C "$CODE2" add local-fork.txt
git -C "$CODE2" commit -q -m "fork: local commit"
FORK2="$(git -C "$CODE2" rev-parse HEAD)"
_assert "non-fast-forward switch is refused" _status 1 \
  bash "$SCRIPT_DIR/switch-update.sh" --code "$CODE2" --prepared "$ROOT/wt-stale" --root "$LIB2"
_assert "non-fast-forward switch keeps HEAD" test "$(git -C "$CODE2" rev-parse HEAD)" = "$FORK2"
git -C "$CODE2" worktree remove --force "$ROOT/wt-stale"
rm -f "$ROOT/wt-stale.ready"
bash "$SCRIPT_DIR/prepare-update.sh" --code "$CODE2" --dest "$ROOT/wt-foreign" \
  --commit "$TARGET" --verify-cmd "test -f viewer.py" >/dev/null
python3 - "$PORT2" <<'PY' &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()

    def log_message(self, fmt, *log_args):
        return

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
FOREIGN_PID=$!
foreign_ready=0
for _ in $(seq 1 50); do
  if curl -sf --connect-timeout 1 --max-time 2 "http://127.0.0.1:${PORT2}/" >/dev/null 2>&1; then
    foreign_ready=1
    break
  fi
  sleep 0.1
done
_assert "foreign listener answers" test "$foreign_ready" = 1
_assert "foreign listener is up" kill -0 "$FOREIGN_PID"
_assert "foreign listener blocks the switch" _status 1 \
  bash "$SCRIPT_DIR/switch-update.sh" --code "$CODE2" --prepared "$ROOT/wt-foreign" --root "$LIB2"
_assert "foreign listener is still alive" kill -0 "$FOREIGN_PID"
_assert "foreign listener keeps the old commit" test "$(git -C "$CODE2" rev-parse HEAD)" = "$FORK2"

_assert "prepare does not reset or clean" _lacks_file 'git (reset|clean)|git checkout --' \
  "$SCRIPT_DIR/prepare-update.sh"
# The rollback uses `git reset --keep`, which refuses to overwrite a local change. Nothing
# that discards one: no hard/merge/mixed/soft reset, clean, checkout --, or stash.
_assert "switch does not discard local changes" _lacks_file \
  'git (reset --(hard|merge|mixed|soft)|clean)|git checkout --|git stash' "$SCRIPT_DIR/switch-update.sh"

REAL_AFTER="$(real_listeners)"
_assert "installed viewer listener is unchanged" test "$REAL_AFTER" = "$REAL_BEFORE"
if [[ -n "$APP_BEFORE" ]]; then
  _assert "installed bundle timestamp is unchanged" \
    test "$(stat -f %m /Applications/Facet.app/Contents/Info.plist)" = "$APP_BEFORE"
fi

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
