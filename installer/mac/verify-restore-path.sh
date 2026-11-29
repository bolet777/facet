#!/usr/bin/env bash
# restore-snapshot.sh puts the database where the restored install.env says it is.
# Each success case is proven by the real launcher: a temporary instance is started
# from the restored library and must report DB_PATH, the rows of that very file, and
# keep the access gate. A file on disk proves none of that.
#
# Temporary libraries, clones, ports and bundles only. The installed app, the real
# library, ~/.config/facet and port 5001 are never read or written.
set -euo pipefail

VL_PREFIX=facet-restore-path
# shellcheck source=verify-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/verify-lib.sh"
SCRIPT_DIR="$VL_SCRIPT_DIR"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
RESTORE="$SCRIPT_DIR/restore-snapshot.sh"
SNAPSHOT="$SCRIPT_DIR/snapshot-install.sh"

CODE="$VL_ROOT/code"
mkdir -p "$CODE/api"
git -C "$CODE" init -q
git -C "$CODE" symbolic-ref HEAD refs/heads/master
cp "$REPO/api/access_key.py" "$CODE/api/access_key.py"
vl_write_stub_viewer "$CODE"
git -C "$CODE" add -A
git -C "$CODE" commit -q -m base
CODE="$(physical "$CODE")"

# A bundle the restore accepts: the current launcher plus a binary naming /api/access.
BUNDLE="$VL_ROOT/Protected.app"
mkdir -p "$BUNDLE/Contents/Resources" "$BUNDLE/Contents/MacOS"
cp "$SCRIPT_DIR/launch-facet.sh" "$BUNDLE/Contents/Resources/launch-facet.sh"
printf '/api/access\n' >"$BUNDLE/Contents/MacOS/Facet"

hash_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mtime_of() { stat -f %m "$1"; }

# make_source NAME DB_FILE DB_LINE [EXTRA_ENV...] : a library named NAME whose database is
# DB_FILE, declared by DB_LINE in install.env ("" leaves the launcher default). Sets SRC, SNAP, PORT.
make_source() {
  local name="$1" dbfile="$2" dbline="$3"
  shift 3
  SRC="$VL_ROOT/src/$name"
  SNAP="$VL_ROOT/snap/$name"
  mkdir -p "$VL_ROOT/src" "$VL_ROOT/snap"
  PORT="$(free_port)"
  vl_write_library "$SRC" "$CODE" "$PORT" "$dbline"
  local extra
  for extra in "$@"; do printf '%s\n' "$extra" >>"$SRC/install.env"; done
  vl_make_db "$dbfile" "kept-$name" "second-$name"
  printf 'secret-key-%s\n' "$name" >"$SRC/data/access.key"
  chmod 600 "$SRC/data/access.key"
  bash "$SNAPSHOT" --root "$SRC" --dest "$SNAP" --code "$CODE" >/dev/null
}

# check_restored NAME DEST DB_FILE : the real launcher, on the restored library.
check_restored() {
  local name="$1" dest="$2" dbfile="$3" port pid
  vl_register_library "$dest"
  port="$(awk -F= '$1=="FACET_PORT"{print $2; exit}' "$dest/install.env")"
  _assert "$name: restored database is at the configured path" test -f "$dbfile"
  _assert "$name: restored database is private" test "$(stat -f '%Lp' "$dbfile")" = 600
  _assert "$name: restored access key is the saved one" \
    test "$(cat "$dest/data/access.key")" = "$(cat "$SRC/data/access.key")"
  _assert "$name: exactly one database file was restored" \
    test "$(find "$dest/data" -name '*.db' | wc -l | tr -d ' ')" = 1
  if ! FACET_INSTALL_ROOT="$dest" bash "$SCRIPT_DIR/launch-facet.sh" run; then
    _assert "$name: the launcher started a viewer" false
    return 0
  fi
  pid="$(vl_server_pid "$port")"
  _assert "$name: the launcher started a viewer" test -n "$pid"
  _assert "$name: launch state records exactly the restored database" \
    test "$(awk -F= '$1=="db_path"{print substr($0, index($0,"=")+1); exit}' "$dest/data/facet-viewer.launch")" = "$dbfile"
  _assert "$name: the viewer got DB_PATH of the restored database" \
    test "$(vl_state_field "$port" db_path "$dest")" = "$dbfile"
  _assert "$name: the viewer reads the expected rows" \
    test "$(vl_state_field "$port" photos "$dest")" = "[\"kept-$name\", \"second-$name\"]"
  _assert "$name: the viewer received the access key" test "$(vl_state_field "$port" gated "$dest")" = True
  _assert "$name: no key is refused" \
    test "$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 "http://127.0.0.1:${port}/state")" = 403
  _assert "$name: the restored key is accepted" \
    test "$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 \
      -H "X-Facet-Access-Key: $(cat "$SRC/data/access.key")" "http://127.0.0.1:${port}/state")" = 200
  FACET_INSTALL_ROOT="$dest" bash "$SCRIPT_DIR/launch-facet.sh" stop
  _assert "$name: the temporary viewer is stopped" test -z "$(vl_server_pid "$port")"
}

restore_into() { # DEST
  bash "$RESTORE" --snapshot "$SNAP" --root "$1" --code "$CODE" --bundle "$BUNDLE" >"$VL_ROOT/restore.out" 2>"$VL_ROOT/restore.err"
}

# --- default name: no DB_PATH in install.env -> data/photo_scores.db --------------
echo "--- default database name"
make_source default "$VL_ROOT/src/default/data/photo_scores.db" ""
DEST="$VL_ROOT/out/default"
_assert "default: restore succeeds" restore_into "$DEST"
check_restored default "$DEST" "$DEST/data/photo_scores.db"
_assert "default: no library.db was invented" test ! -e "$DEST/data/library.db"

# --- explicit data/library.db ------------------------------------------------------
echo "--- library.db"
make_source libdb "$VL_ROOT/src/libdb/data/library.db" "$VL_ROOT/src/libdb/data/library.db"
DEST="$VL_ROOT/out/libdb"
_assert "libdb: restore succeeds" restore_into "$DEST"
check_restored libdb "$DEST" "$DEST/data/library.db"

# --- custom name librairies_scores.db ---------------------------------------------
echo "--- librairies_scores.db"
make_source custom "$VL_ROOT/src/custom/data/librairies_scores.db" "$VL_ROOT/src/custom/data/librairies_scores.db"
DEST="$VL_ROOT/out/custom"
_assert "custom: restore succeeds" restore_into "$DEST"
check_restored custom "$DEST" "$DEST/data/librairies_scores.db"
_assert "custom: install.env names the restored file" grep -q "librairies_scores.db" "$DEST/install.env"
_assert "custom: install.env does not name the source library" _lacks_file "$VL_ROOT/src/custom" "$DEST/install.env"

# --- paths with spaces --------------------------------------------------------------
echo "--- paths with spaces"
make_source "spaced lib" "$VL_ROOT/src/spaced lib/data/my photos.db" "$VL_ROOT/src/spaced lib/data/my photos.db"
DEST="$VL_ROOT/out/new lib with space/Facet library"
_assert "spaces: restore succeeds" restore_into "$DEST"
check_restored "spaced lib" "$DEST" "$DEST/data/my photos.db"

# --- an old absolute DB_PATH ---------------------------------------------------------
echo "--- old absolute DB_PATH under the source root"
make_source abs "$VL_ROOT/src/abs/data/librairies_scores.db" "$VL_ROOT/src/abs/data/librairies_scores.db"
DEST="$VL_ROOT/out/abs"
SRC_DB_HASH="$(hash_of "$VL_ROOT/src/abs/data/librairies_scores.db")"
SRC_DB_MTIME="$(mtime_of "$VL_ROOT/src/abs/data/librairies_scores.db")"
_assert "abs: restore succeeds" restore_into "$DEST"
check_restored abs "$DEST" "$DEST/data/librairies_scores.db"
_assert "abs: the source database is byte-identical" \
  test "$(hash_of "$VL_ROOT/src/abs/data/librairies_scores.db")" = "$SRC_DB_HASH"
_assert "abs: the source database was not touched" \
  test "$(mtime_of "$VL_ROOT/src/abs/data/librairies_scores.db")" = "$SRC_DB_MTIME"

echo "--- absolute DB_PATH outside the source root"
EXT="$VL_ROOT/external disk"
make_source outside "$EXT/photos.db" "$EXT/photos.db"
DEST="$VL_ROOT/out/outside"
EXT_HASH="$(hash_of "$EXT/photos.db")"
EXT_MTIME="$(mtime_of "$EXT/photos.db")"
EXT_LS="$(ls -A "$EXT")"
_assert "outside: restore succeeds" restore_into "$DEST"
_assert "outside: the relocation is announced" grep -q "hors de la bibliothèque" "$VL_ROOT/restore.out"
check_restored outside "$DEST" "$DEST/data/photos.db"
_assert "outside: the last DB_PATH in install.env is the restored database" \
  test "$(grep '^DB_PATH=' "$DEST/install.env" | tail -1)" = "DB_PATH=$DEST/data/photos.db"
_assert "outside: the external database is byte-identical" test "$(hash_of "$EXT/photos.db")" = "$EXT_HASH"
_assert "outside: the external database was not touched" test "$(mtime_of "$EXT/photos.db")" = "$EXT_MTIME"
_assert "outside: nothing was added next to the external database" test "$(ls -A "$EXT")" = "$EXT_LS"

echo "--- config and logs outside the source root"
CFGDIR="$VL_ROOT/elsewhere"
mkdir -p "$CFGDIR"
printf '{"marker": true}\n' >"$CFGDIR/my-scoring.json"
make_source outcfg "$VL_ROOT/src/outcfg/data/librairies_scores.db" "$VL_ROOT/src/outcfg/data/librairies_scores.db" \
  "FACET_CONFIG=\"$CFGDIR/my-scoring.json\"" "FACET_LOG_DIR=\"$CFGDIR/logs\""
DEST="$VL_ROOT/out/outcfg"
CFG_HASH="$(hash_of "$CFGDIR/my-scoring.json")"
_assert "outcfg: restore succeeds" restore_into "$DEST"
check_restored outcfg "$DEST" "$DEST/data/librairies_scores.db"
_assert "outcfg: the configuration is restored where the launcher looks" test -f "$DEST/config/my-scoring.json"
_assert "outcfg: restored configuration has the saved content" \
  test "$(cat "$DEST/config/my-scoring.json")" = '{"marker": true}'
_assert "outcfg: the launcher logs inside the restored library" test -d "$DEST/logs"
_assert "outcfg: nothing was written in the old log directory" test ! -e "$CFGDIR/logs"
_assert "outcfg: the source configuration is untouched" test "$(hash_of "$CFGDIR/my-scoring.json")" = "$CFG_HASH"

# --- refusals ---------------------------------------------------------------------------
echo "--- refusals write nothing"
make_source refuse "$VL_ROOT/src/refuse/data/librairies_scores.db" "$VL_ROOT/src/refuse/data/librairies_scores.db"
OCC="$VL_ROOT/out/occupied"
mkdir -p "$OCC/data"
printf 'precious\n' >"$OCC/data/librairies_scores.db"
printf 'old env\n' >"$OCC/install.env"
OCC_DB="$(hash_of "$OCC/data/librairies_scores.db")"
OCC_ENV="$(hash_of "$OCC/install.env")"
_assert "occupied destination is refused" _status 1 restore_into "$OCC"
_assert "occupied: the existing database is byte-identical" test "$(hash_of "$OCC/data/librairies_scores.db")" = "$OCC_DB"
_assert "occupied: the existing install.env is byte-identical" test "$(hash_of "$OCC/install.env")" = "$OCC_ENV"
_assert "occupied: nothing else appeared" test "$(find "$OCC" -type f | wc -l | tr -d ' ')" = 2

INC="$VL_ROOT/snap/incomplete"
cp -R "$SNAP" "$INC"
rm -f "$INC/COMPLETE"
EMPTYDEST="$VL_ROOT/out/empty-existing"
mkdir -p "$EMPTYDEST"
_assert "incomplete snapshot is refused" _status 2 \
  bash "$RESTORE" --snapshot "$INC" --root "$EMPTYDEST" --code "$CODE" --bundle "$BUNDLE"
_assert "incomplete: an existing empty destination stays empty" test -z "$(ls -A "$EMPTYDEST")"
_assert "incomplete: an absent destination is not created" _status 2 \
  bash "$RESTORE" --snapshot "$INC" --root "$VL_ROOT/out/never" --code "$CODE" --bundle "$BUNDLE"
_assert "incomplete: nothing exists at that path" test ! -e "$VL_ROOT/out/never"

# A copy that fails halfway removes what this run wrote (and only that): a half restore
# would otherwise look like a library.
make_source midway "$VL_ROOT/src/midway/data/librairies_scores.db" "$VL_ROOT/src/midway/data/librairies_scores.db"
MID="$VL_ROOT/snap/midway-unreadable"
cp -R "$SNAP" "$MID"
chmod 000 "$MID/database/library.db"
_assert "an unreadable database aborts the restore" _status_log 1 \
  bash "$RESTORE" --snapshot "$MID" --root "$VL_ROOT/out/deep/er/midway" --code "$CODE" --bundle "$BUNDLE"
_assert "midway: nothing remains, parents included" test ! -e "$VL_ROOT/out/deep"
mkdir -p "$VL_ROOT/out/midway-existing"
printf 'mine\n' >"$VL_ROOT/out/midway-existing/.keep-out"
_assert "midway: a non-empty destination is refused before any copy" _status 1 \
  bash "$RESTORE" --snapshot "$MID" --root "$VL_ROOT/out/midway-existing" --code "$CODE" --bundle "$BUNDLE"
_assert "midway: the user's file is still there alone" test "$(ls -A "$VL_ROOT/out/midway-existing")" = ".keep-out"
mkdir -p "$VL_ROOT/out/midway-empty"
_assert "midway: an existing empty destination aborts too" _status 1 \
  bash "$RESTORE" --snapshot "$MID" --root "$VL_ROOT/out/midway-empty" --code "$CODE" --bundle "$BUNDLE"
_assert "midway: the empty destination is empty again" test -z "$(ls -A "$VL_ROOT/out/midway-empty")"
chmod 600 "$MID/database/library.db"

make_source relative "$VL_ROOT/src/relative/data/rel.db" "data/rel.db"
_assert "a relative DB_PATH is refused" _status_log 5 \
  bash "$RESTORE" --snapshot "$SNAP" --root "$VL_ROOT/out/relative" --code "$CODE" --bundle "$BUNDLE"
_assert "relative: the refusal says why" _says "relatif"
_assert "relative: nothing was created" test ! -e "$VL_ROOT/out/relative"

make_source reserved "$EXT/access.key" "$EXT/access.key"
_assert "a database named like the access key is refused" _status_log 5 \
  bash "$RESTORE" --snapshot "$SNAP" --root "$VL_ROOT/out/reserved" --code "$CODE" --bundle "$BUNDLE"
_assert "reserved: nothing was created" test ! -e "$VL_ROOT/out/reserved"

make_source samecfg "$VL_ROOT/src/samecfg/data/x.json" "$VL_ROOT/src/samecfg/data/x.json" \
  "FACET_CONFIG=\"$VL_ROOT/src/samecfg/data/x.json\""
_assert "a database and configuration sharing one path are refused" _status 5 \
  bash "$RESTORE" --snapshot "$SNAP" --root "$VL_ROOT/out/samecfg" --code "$CODE" --bundle "$BUNDLE"
_assert "samecfg: nothing was created" test ! -e "$VL_ROOT/out/samecfg"

_assert "the restore script never calls rm -rf on the destination" _lacks_file 'rm -rf "?\$ROOT' "$RESTORE"
vl_finish
