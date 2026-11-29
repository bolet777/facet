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

started="$(date +%s)"
bash "$SCRIPT_DIR/snapshot-install.sh" \
  --root "$LIB" --dest "$SNAP" --code "$CODE" --bundle "$ROOT/Fake.app" \
  >"$ROOT/stdout.txt"
elapsed="$(( $(date +%s) - started ))"
_assert "real snapshot returns while a writer holds the database" test "$elapsed" -lt 20
_assert "writer was still alive during that snapshot" kill -0 "$writer"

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
_assert "published snapshot is marked complete" test -f "$SNAP/COMPLETE"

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

set +e
bash "$SCRIPT_DIR/snapshot-install.sh" --root "$LIB" --dest "$ROOT/missing-bundle" \
  --code "$CODE" --bundle "$ROOT/no-such.app" >"$ROOT/missing.out" 2>"$ROOT/missing.err"
missing_rc=$?
set -e
_assert "missing bundle is refused" test "$missing_rc" -ne 0
_assert "missing bundle creates no destination" test ! -e "$ROOT/missing-bundle"
_assert "missing bundle is not announced as written" _lacks "Sauvegarde écrite" "$ROOT/missing.out"
_assert "missing bundle leaves no incoming directory" \
  bash -c '! compgen -G "$1"/.facet-snapshot.incoming.* >/dev/null' _ "$ROOT"

LIBBAD="$ROOT/library-unreadable"
mkdir -p "$LIBBAD/data" "$LIBBAD/config"
cp "$LIB/config/scoring_config.json" "$LIBBAD/config/scoring_config.json"
printf 'not-a-database\n' >"$LIBBAD/data/library.db"
chmod 000 "$LIBBAD/data/library.db"
cat >"$LIBBAD/install.env" <<EOF
FACET_INSTALL_ROOT="$LIBBAD"
FACET_CODE="$CODE"
DB_PATH="$LIBBAD/data/library.db"
FACET_CONFIG="$LIBBAD/config/scoring_config.json"
EOF
set +e
bash "$SCRIPT_DIR/snapshot-install.sh" --root "$LIBBAD" --dest "$ROOT/unreadable-snap" \
  --code "$CODE" >"$ROOT/unreadable.out" 2>"$ROOT/unreadable.err"
unreadable_rc=$?
set -e
chmod 600 "$LIBBAD/data/library.db" || true
_assert "unreadable database is refused" test "$unreadable_rc" -ne 0
_assert "unreadable database creates no destination" test ! -e "$ROOT/unreadable-snap"
_assert "unreadable database is not announced as written" _lacks "Sauvegarde écrite" "$ROOT/unreadable.out"

LIBLOCK="$ROOT/library-locked"
mkdir -p "$LIBLOCK/data" "$LIBLOCK/config"
cp "$LIB/config/scoring_config.json" "$LIBLOCK/config/scoring_config.json"
cat >"$LIBLOCK/install.env" <<EOF
FACET_INSTALL_ROOT="$LIBLOCK"
FACET_CODE="$CODE"
DB_PATH="$LIBLOCK/data/library.db"
FACET_CONFIG="$LIBLOCK/config/scoring_config.json"
EOF
# DELETE + EXCLUSIVE makes backup_step return BUSY. CPython retries that
# forever unless the progress callback aborts. WAL does not: a second
# connection can finish, which the first snapshot already covers.
python3 - "$LIBLOCK/data/library.db" <<'PY' &
import sqlite3, sys, time
db = sys.argv[1]
hold = sqlite3.connect(db)
hold.execute("PRAGMA journal_mode=DELETE")
hold.execute("CREATE TABLE photos (name TEXT)")
hold.execute("INSERT INTO photos VALUES ('kept')")
hold.commit()
hold.execute("BEGIN EXCLUSIVE")
hold.execute("INSERT INTO photos VALUES ('open')")
open(db + ".locked", "w").close()
time.sleep(30)
hold.rollback()
PY
locker=$!
for _ in $(seq 1 50); do
  [[ -f "$LIBLOCK/data/library.db.locked" ]] && break
  sleep 0.05
done
set +e
FACET_SNAPSHOT_STALL_SEC=2 bash "$SCRIPT_DIR/snapshot-install.sh" \
  --root "$LIBLOCK" --dest "$ROOT/locked-snap" --code "$CODE" \
  >"$ROOT/locked.out" 2>"$ROOT/locked.err" &
snap_pid=$!
locked_hung=0
for _ in $(seq 1 40); do
  if ! kill -0 "$snap_pid" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if kill -0 "$snap_pid" 2>/dev/null; then
  locked_hung=1
  kill "$snap_pid" 2>/dev/null || true
fi
wait "$snap_pid" 2>/dev/null
locked_rc=$?
set -e
kill "$locker" 2>/dev/null || true
wait "$locker" 2>/dev/null || true
_assert "busy backup does not hang the real snapshot" test "$locked_hung" -eq 0
_assert "busy backup is refused" test "$locked_rc" -ne 0
_assert "busy backup creates no destination" test ! -e "$ROOT/locked-snap"
_assert "busy backup is not announced as written" _lacks "Sauvegarde écrite" "$ROOT/locked.out"
_assert "busy backup names the stalled copy" grep -q 'no progress' "$ROOT/locked.err"

if [[ "$FAIL" -ne 0 ]]; then
  echo "$FAIL failed, $PASS passed" >&2
  exit 1
fi
echo "=== $PASS passed, 0 failed ==="
