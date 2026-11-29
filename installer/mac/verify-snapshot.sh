#!/usr/bin/env bash
# Sauvegarde sur une bibliothèque fictive. Ne lit pas la bibliothèque réelle.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(mktemp -d /tmp/facet-snapshot-test.XXXXXX)"
export HOME="$ROOT/home"
mkdir -p "$HOME"
unset FACET_INSTALL_ROOT FACET_ACCESS_KEY DB_PATH FACET_CONFIG FACET_CODE || true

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
    echo "FAIL $name" >&2
    FAIL=$((FAIL + 1))
  fi
}

_lacks() { ! grep -F -q -e "$1" "$2"; }

LIB="$ROOT/library"
CODE="$ROOT/code"
SNAP="$ROOT/snap"
mkdir -p "$LIB/data" "$LIB/config" "$LIB/logs" "$CODE"

export GIT_AUTHOR_NAME=facet-test GIT_AUTHOR_EMAIL=facet-test@example.com
export GIT_COMMITTER_NAME=facet-test GIT_COMMITTER_EMAIL=facet-test@example.com
git -C "$CODE" init -q
git -C "$CODE" checkout -q -b master
printf 'committed\n' >"$CODE/README"
git -C "$CODE" add README
git -C "$CODE" commit -q -m base
SHA="$(git -C "$CODE" rev-parse HEAD)"

# One process stays connected so SQLite does not checkpoint the WAL on close.
python3 - "$LIB/data/library.db" <<'PY' &
import sqlite3, sys, time
db = sys.argv[1]
hold = sqlite3.connect(db)
hold.execute("PRAGMA journal_mode=WAL")
hold.execute("CREATE TABLE photos (id INTEGER PRIMARY KEY, name TEXT)")
hold.execute("INSERT INTO photos (name) VALUES ('committed-before')")
hold.commit()
hold.execute("PRAGMA wal_autocheckpoint=0")
writer = sqlite3.connect(db)
writer.execute("PRAGMA wal_autocheckpoint=0")
writer.execute("INSERT INTO photos (name) VALUES ('wal-commit')")
writer.commit()
writer.close()
hold.execute("BEGIN IMMEDIATE")
hold.execute("INSERT INTO photos (name) VALUES ('open-transaction')")
open(db + ".writer", "w").close()
time.sleep(30)
hold.rollback()
PY
writer=$!
for _ in $(seq 1 50); do
  [[ -f "$LIB/data/library.db.writer" ]] && break
  sleep 0.05
done

printf 'secret-marker-key\n' >"$LIB/data/access.key"
chmod 600 "$LIB/data/access.key"
printf '{}\n' >"$LIB/config/scoring_config.json"
cat >"$LIB/install.env" <<EOF
FACET_INSTALL_ROOT="$LIB"
FACET_CODE="$CODE"
DB_PATH="$LIB/data/library.db"
FACET_CONFIG="$LIB/config/scoring_config.json"
FACET_PORT=58993
FACET_UI=webview
EOF
chmod 600 "$LIB/install.env"
mkdir -p "$CODE/client/dist"
printf 'built-client\n' >"$CODE/client/dist/marker.txt"
mkdir -p "$ROOT/Fake.app/Contents"
printf 'bundle\n' >"$ROOT/Fake.app/Contents/Info.plist"

bash "$SCRIPT_DIR/snapshot-install.sh" \
  --root "$LIB" --dest "$SNAP" --code "$CODE" --bundle "$ROOT/Fake.app" \
  >"$ROOT/stdout.txt"

cp "$LIB/data/library.db" "$ROOT/main-only.db"
if python3 - "$ROOT/main-only.db" <<'PY'
import sqlite3, sys
try:
    names = {row[0] for row in sqlite3.connect(sys.argv[1]).execute("SELECT name FROM photos")}
except sqlite3.DatabaseError:
    names = set()
raise SystemExit(0 if "wal-commit" not in names else 1)
PY
then
  _assert "copy of the main file alone misses the WAL commit" true
else
  _assert "copy of the main file alone misses the WAL commit" false
fi

kill "$writer" 2>/dev/null || true
wait "$writer" 2>/dev/null || true

mode="$(stat -f '%Lp' "$SNAP")"
_assert "snapshot directory is 700" test "$mode" = "700"
_assert "key mode 600" test "$(stat -f '%Lp' "$SNAP/secrets/access.key")" = "600"
_assert "install.env mode 600" test "$(stat -f '%Lp' "$SNAP/config/install.env")" = "600"
_assert "manifest has no key material" _lacks "secret-marker-key" "$SNAP/MANIFEST.txt"
_assert "classes have no key material" _lacks "secret-marker-key" "$SNAP/CLASSES.txt"
_assert "tools have no key material" _lacks "secret-marker-key" "$SNAP/versions/tools.txt"
_assert "stdout has no key material" _lacks "secret-marker-key" "$ROOT/stdout.txt"
_assert "sha recorded" _lacks "absent" "$SNAP/git/HEAD"
_assert "sha matches" test "$(cat "$SNAP/git/HEAD")" = "$SHA"
_assert "archive present" test -f "$SNAP/git/code.tar"
_assert "client marker copied" test "$(cat "$SNAP/client/dist/marker.txt")" = "built-client"
_assert "bundle copied" test -f "$SNAP/bundle/Fake.app/Contents/Info.plist"
_assert "venv not copied" test ! -d "$SNAP/venv"
_assert "database method recorded" grep -q 'method=sqlite-backup-api' "$SNAP/database/meta.txt"

if python3 - "$SNAP/database/library.db" <<'PY'
import sqlite3, sys
names = {row[0] for row in sqlite3.connect(sys.argv[1]).execute("SELECT name FROM photos")}
ok = "committed-before" in names and "wal-commit" in names and "open-transaction" not in names
raise SystemExit(0 if ok else 1)
PY
then
  _assert "backup keeps committed WAL rows and drops the open transaction" true
else
  _assert "backup keeps committed WAL rows and drops the open transaction" false
fi

printf 'uncommitted\n' >>"$CODE/README"
bash "$SCRIPT_DIR/snapshot-install.sh" \
  --root "$LIB" --dest "$ROOT/snap-dirty" --code "$CODE" >/dev/null
_assert "dirty count recorded" test "$(cat "$ROOT/snap-dirty/git/dirty-count")" -ge 1
tar -xOf "$ROOT/snap-dirty/git/code.tar" README >"$ROOT/archived-readme"
_assert "archive stays at the committed tree" grep -q '^committed$' "$ROOT/archived-readme"
_assert "archive omits the uncommitted edit" _lacks "uncommitted" "$ROOT/archived-readme"

set +e
bash "$SCRIPT_DIR/snapshot-install.sh" --root "$LIB" --dest "$CODE/inside" --code "$CODE" \
  >/dev/null 2>"$ROOT/inside.err"
inside_rc=$?
set -e
_assert "destination inside the clone is refused" test "$inside_rc" -ne 0
_assert "refused destination was not created" test ! -e "$CODE/inside"

set +e
env HOME="$HOME" bash "$SCRIPT_DIR/snapshot-install.sh" --dest "$ROOT/no-root" >/dev/null 2>"$ROOT/noroot.err"
noroot_rc=$?
set -e
_assert "missing --root is refused" test "$noroot_rc" -ne 0
_assert "script did not read a home config" test ! -e "$HOME/.config/facet/install.env"

if [[ "$FAIL" -ne 0 ]]; then
  echo "$FAIL failed, $PASS passed" >&2
  exit 1
fi
echo "=== $PASS passed, 0 failed ==="
