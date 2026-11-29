#!/usr/bin/env bash
# Restauration et protection d'accès sur une installation fictive.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
REAL_HOME="$HOME"
ROOT="$(mktemp -d /tmp/facet-restore-test.XXXXXX)"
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

_lacks_all() {
  local needle="$1"
  shift
  local file
  for file in "$@"; do
    grep -F -q -e "$needle" "$file" && return 1
  done
  return 0
}

LIB="$ROOT/library"
CODE="$ROOT/code"
DEST="$ROOT/restored"
mkdir -p "$LIB/data" "$LIB/config" "$CODE/api"
export GIT_AUTHOR_NAME=facet-test GIT_AUTHOR_EMAIL=facet-test@example.com
export GIT_COMMITTER_NAME=facet-test GIT_COMMITTER_EMAIL=facet-test@example.com
git -C "$CODE" init -q
git -C "$CODE" symbolic-ref HEAD refs/heads/master
cp "$REPO/api/access_key.py" "$CODE/api/access_key.py"
printf 'code\n' >"$CODE/README"
git -C "$CODE" add api/access_key.py README
git -C "$CODE" commit -q -m base

python3 - "$LIB/data/library.db" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE photos (name TEXT)")
con.execute("INSERT INTO photos VALUES ('kept')")
con.commit()
PY
printf 'secret-marker-key\n' >"$LIB/data/access.key"
chmod 600 "$LIB/data/access.key"
printf '{}\n' >"$LIB/config/scoring_config.json"
cat >"$LIB/install.env" <<EOF
FACET_INSTALL_ROOT="$LIB"
FACET_CODE="$CODE"
DB_PATH="$LIB/data/library.db"
FACET_CONFIG="$LIB/config/scoring_config.json"
FACET_PORT=58994
EOF
chmod 600 "$LIB/install.env"

SNAP="$ROOT/snap"
bash "$SCRIPT_DIR/snapshot-install.sh" --root "$LIB" --dest "$SNAP" --code "$CODE" >"$ROOT/snap.out"

protected="$ROOT/Protected.app"
mkdir -p "$protected/Contents/Resources" "$protected/Contents/MacOS"
cp "$SCRIPT_DIR/launch-facet.sh" "$protected/Contents/Resources/launch-facet.sh"
printf '/api/access\n' >"$protected/Contents/MacOS/Facet"

bare="$ROOT/Bare.app"
mkdir -p "$bare/Contents/Resources" "$bare/Contents/MacOS"
printf '#!/bin/bash\necho start\n' >"$bare/Contents/Resources/launch-facet.sh"
printf 'no-gate\n' >"$bare/Contents/MacOS/Facet"

half="$ROOT/Half.app"
mkdir -p "$half/Contents/Resources" "$half/Contents/MacOS"
printf '#!/bin/bash\nFACET_ACCESS_KEY="$key" viewer.py\n' >"$half/Contents/Resources/launch-facet.sh"
printf 'no-entry\n' >"$half/Contents/MacOS/Facet"

set +e
bash "$SCRIPT_DIR/restore-snapshot.sh" --check-bundle "$protected" >"$ROOT/check-ok.out" 2>"$ROOT/check-ok.err"
ok_rc=$?
bash "$SCRIPT_DIR/restore-snapshot.sh" --check-bundle "$bare" >"$ROOT/check-bare.out" 2>"$ROOT/check-bare.err"
bare_rc=$?
bash "$SCRIPT_DIR/restore-snapshot.sh" --check-bundle "$half" >"$ROOT/check-half.out" 2>"$ROOT/check-half.err"
half_rc=$?
set -e
_assert "current launcher bundle is accepted" test "$ok_rc" -eq 0
_assert "bundle without the key is refused" test "$bare_rc" -eq 3
_assert "refusal names the inactive gate" grep -q 'protection resterait inactive' "$ROOT/check-bare.err"
_assert "key without /api/access is refused" test "$half_rc" -eq 3
_assert "half bundle does not claim the gate was disabled" grep -q "n'est pas désactivée" "$ROOT/check-half.err"

bash "$SCRIPT_DIR/restore-snapshot.sh" \
  --snapshot "$SNAP" --root "$DEST" --code "$CODE" --bundle "$protected" \
  >"$ROOT/restore.out" 2>"$ROOT/restore.err"
_assert "restored key mode 600" test "$(stat -f '%Lp' "$DEST/data/access.key")" = "600"
_assert "restored install.env mode 600" test "$(stat -f '%Lp' "$DEST/install.env")" = "600"
_assert "restore output hides the key" _lacks_all "secret-marker-key" "$ROOT/restore.out" "$ROOT/restore.err"
python3 - "$LIB/data/access.key" "$DEST/data/access.key" <<'PY'
import sys
raise SystemExit(0 if open(sys.argv[1],"rb").read()==open(sys.argv[2],"rb").read() else 1)
PY
_assert "restored key bytes match" test $? -eq 0
python3 - "$DEST/data/library.db" <<'PY'
import sqlite3, sys
names = [row[0] for row in sqlite3.connect(sys.argv[1]).execute("SELECT name FROM photos")]
raise SystemExit(0 if names == ["kept"] else 1)
PY
_assert "restored database keeps the committed row" test $? -eq 0
_assert "restored config points at the new root" grep -q "$DEST" "$DEST/install.env"
_assert "restored config does not point at the source library" _lacks_all "$LIB" "$DEST/install.env"

set +e
bash "$SCRIPT_DIR/restore-snapshot.sh" \
  --snapshot "$SNAP" --root "$DEST" --code "$CODE" --bundle "$protected" \
  >/dev/null 2>"$ROOT/second.err"
second_rc=$?
set -e
_assert "second restore refuses a non-empty destination" test "$second_rc" -ne 0
python3 - "$LIB/data/access.key" "$DEST/data/access.key" <<'PY'
import sys
raise SystemExit(0 if open(sys.argv[1],"rb").read()==open(sys.argv[2],"rb").read() else 1)
PY
_assert "refused restore leaves the key in place" test $? -eq 0

set +e
bash "$SCRIPT_DIR/restore-snapshot.sh" \
  --snapshot "$SNAP" --root "$ROOT/bare-dest" --code "$CODE" --bundle "$bare" \
  >/dev/null 2>"$ROOT/bare-dest.err"
bare_dest_rc=$?
set -e
_assert "unprotected bundle writes nothing" test "$bare_dest_rc" -eq 3
_assert "unprotected restore created no destination" test ! -e "$ROOT/bare-dest"
_assert "source key still present" test -f "$LIB/data/access.key"

empty_code="$ROOT/empty-code"
mkdir -p "$empty_code"
printf 'no route\n' >"$empty_code/README"
set +e
bash "$SCRIPT_DIR/restore-snapshot.sh" \
  --snapshot "$SNAP" --root "$ROOT/old-code-dest" --code "$empty_code" --bundle "$protected" \
  >/dev/null 2>"$ROOT/old-code.err"
old_rc=$?
set -e
_assert "code without the access route is refused" test "$old_rc" -eq 4
_assert "incompatible code writes nothing" test ! -e "$ROOT/old-code-dest"
_assert "incompatible code message keeps the gate" grep -q "n'est pas désactivée" "$ROOT/old-code.err"

incomplete="$ROOT/incomplete-snap"
cp -R "$SNAP" "$incomplete"
rm -f "$incomplete/COMPLETE"
set +e
bash "$SCRIPT_DIR/restore-snapshot.sh" \
  --snapshot "$incomplete" --root "$ROOT/incomplete-dest" --code "$CODE" --bundle "$protected" \
  >/dev/null 2>"$ROOT/incomplete.err"
incomplete_rc=$?
set -e
_assert "incomplete snapshot is refused" test "$incomplete_rc" -eq 2
_assert "incomplete snapshot writes nothing" test ! -e "$ROOT/incomplete-dest"
_assert "incomplete snapshot is named" grep -q 'publication non terminée' "$ROOT/incomplete.err"

historical="$REAL_HOME/.local/share/facet/app-backups/Facet.app.functional-20261129121022-60f79c22"
if [[ -d "$historical" ]]; then
  set +e
  bash "$SCRIPT_DIR/restore-snapshot.sh" --check-bundle "$historical" >/dev/null 2>"$ROOT/historical.err"
  historical_rc=$?
  set -e
  _assert "saved 60f79c22 bundle is not treated as protected" test "$historical_rc" -eq 3
else
  echo "SKIP saved 60f79c22 bundle is not on this machine"
fi

if [[ "$FAIL" -ne 0 ]]; then
  echo "$FAIL failed, $PASS passed" >&2
  exit 1
fi
echo "=== $PASS passed, 0 failed ==="
