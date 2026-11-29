#!/usr/bin/env bash
# update-facet-mac.sh on throwaway repos, libraries and bundles only.
# Nothing here fetches the real remotes, listens on port 5001, or replaces
# /Applications/Facet.app.
set -euo pipefail

VL_PREFIX=facet-update-orchestrator
# shellcheck source=verify-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/verify-lib.sh"
SCRIPT_DIR="$VL_SCRIPT_DIR"
UPDATE="$(cd "$SCRIPT_DIR/../.." && pwd)/update-facet-mac.sh"
REAL_REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
REAL_HEAD="$(git -C "$REAL_REPO" rev-parse HEAD)"
REAL_UPSTREAM="$(git -C "$REAL_REPO" rev-parse upstream/master 2>/dev/null || true)"
REAL_STATUS="$(git -C "$REAL_REPO" status --porcelain)"

mkdir -p "$VL_ROOT/bin"
cat >"$VL_ROOT/bin/npm" <<'SH'
#!/usr/bin/env bash
case "$1" in
  ci) exit 0 ;;
  run)
    [[ -z "${NPM_SHIM_FAIL:-}" ]] || { echo "npm shim: build failed" >&2; exit 1; }
    mkdir -p dist/client/browser
    cp ../VERSION dist/client/browser/index.html
    ;;
esac
SH
chmod +x "$VL_ROOT/bin/npm"
export PATH="$VL_ROOT/bin:$PATH"

cat >"$VL_ROOT/rebuild.sh" <<'SH'
#!/usr/bin/env bash
# Stand-in for rebuild-deploy-mac.sh. Never calls install.sh or touches
# /Applications. On failure it puts the previous bundle back, as the real
# script's cleanup does, and prints no PREVIOUS_BUNDLE line.
set -euo pipefail
dest=""
skip=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dest) dest="${2:-}"; shift 2 ;;
    --skip-install) skip=1; shift ;;
    --skip-client|--keep-previous) shift ;;
    *) echo "rebuild stub: option inconnue: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$dest" ]] || { echo "rebuild stub: --dest manquant" >&2; exit 2; }
echo "REBUILD dest=$dest skip_install=$skip"
prev="${dest}.previous"
if [[ -e "$dest" || -L "$dest" ]]; then
  rm -rf "$prev"
  mv "$dest" "$prev"
fi
if [[ "${FACET_ORCH_REBUILD_FAIL:-}" == 1 ]]; then
  if [[ -e "$prev" ]]; then
    mv "$prev" "$dest"
  fi
  echo "rebuild stub: échec demandé" >&2
  exit 1
fi
sha="$(git -C "${FACET_ORCH_CODE:?}" rev-parse HEAD)"
if [[ "${FACET_ORCH_REBUILD_BAD_COMMIT:-}" == 1 ]]; then
  sha="0000000000000000000000000000000000000000"
fi
mkdir -p "$dest/Contents"
cat >"$dest/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>ca.bolet777.facet.viewer</string>
  <key>FacetBuildCommit</key>
  <string>${sha}</string>
</dict>
</plist>
EOF
if [[ -e "$prev" ]]; then
  printf 'PREVIOUS_BUNDLE=%s\n' "$prev"
fi
SH
chmod +x "$VL_ROOT/rebuild.sh"
REBUILD="$VL_ROOT/rebuild.sh"

# build_world NAME — upstream bare, fork bare, served fork on master, stub viewer.
build_world() {
  W_DIR="$VL_ROOT/$1"
  mkdir -p "$W_DIR"
  W_UP="$W_DIR/upstream.git"
  W_FORKREMOTE="$W_DIR/fork.git"
  git init -q --bare "$W_UP"
  git init -q --bare "$W_FORKREMOTE"
  git -C "$W_UP" symbolic-ref HEAD refs/heads/master
  git -C "$W_FORKREMOTE" symbolic-ref HEAD refs/heads/master
  W_SIDE="$W_DIR/side"
  git init -q "$W_SIDE"
  git -C "$W_SIDE" symbolic-ref HEAD refs/heads/master
  vl_write_stub_viewer "$W_SIDE"
  printf 'line1\nshared\nline3\n' >"$W_SIDE/README"
  printf 'v1\n' >"$W_SIDE/VERSION"
  printf 'version = "1.0.0"\n' >"$W_SIDE/pyproject.toml"
  printf 'base==1\n' >"$W_SIDE/requirements.txt"
  mkdir -p "$W_SIDE/db"
  printf 'SCHEMA_VERSION = 1\nMIGRATIONS = []\n' >"$W_SIDE/db/schema.py"
  cat >"$W_SIDE/database.py" <<'PY'
from pathlib import Path
Path("MIGRATED").touch()
PY
  mkdir -p "$W_SIDE/client/src"
  printf '{}\n' >"$W_SIDE/client/package.json"
  printf 'one\n' >"$W_SIDE/client/src/app.txt"
  printf 'dist/\n' >"$W_SIDE/.gitignore"
  git -C "$W_SIDE" add -A
  git -C "$W_SIDE" commit -q -m "upstream base"
  git -C "$W_SIDE" remote add origin "$W_UP"
  git -C "$W_SIDE" push -q origin master

  W_CODE="$W_DIR/fork"
  git clone -q "$W_UP" "$W_CODE"
  git -C "$W_CODE" remote rename origin upstream
  git -C "$W_CODE" remote add origin "$W_FORKREMOTE"
  W_CODE="$(physical "$W_CODE")"
  mkdir -p "$W_CODE/installer/mac"
  cat >"$W_CODE/installer/mac/verify-launcher-config.sh" <<'SH'
#!/usr/bin/env bash
if [[ -f FAIL_VERIFY ]]; then
  echo "verification refused" >&2
  exit 1
fi
exit 0
SH
  printf 'fork-only\n' >"$W_CODE/fork-only.txt"
  git -C "$W_CODE" add -A
  git -C "$W_CODE" commit -q -m "fork: macOS integration"
  git -C "$W_CODE" push -q origin master
  W_HEAD="$(git -C "$W_CODE" rev-parse HEAD)"

  W_UPWORK="$W_DIR/upstream-work"
  git clone -q "$W_UP" "$W_UPWORK"
  W_PREP="$W_DIR/work"
  W_SNAP="$W_DIR/snapshot"
  W_APP="$W_DIR/Facet.app"
  mkdir -p "$W_APP/Contents"
  printf 'old\n' >"$W_APP/Contents/marker"

  W_PORT="$(free_port)"
  W_LIB="$W_DIR/library"
  vl_write_library "$W_LIB" "$W_CODE" "$W_PORT"
  vl_make_db "$W_LIB/data/photo_scores.db" seed
  FACET_INSTALL_ROOT="$W_LIB" bash "$SCRIPT_DIR/launch-facet.sh" run
  W_PID="$(vl_server_pid "$W_PORT")"
  [[ -n "$W_PID" ]] || { echo "viewer did not start on $W_PORT" >&2; exit 1; }
  [[ "$W_PORT" != 5001 ]] || { echo "refusing port 5001" >&2; exit 1; }
}

publish_upstream() {
  git -C "$W_UPWORK" add -A
  git -C "$W_UPWORK" commit -q -m "$1"
  git -C "$W_UPWORK" push -q origin master
}

publish_fork() {
  git -C "$W_CODE" add -A
  git -C "$W_CODE" commit -q -m "$1"
  git -C "$W_CODE" push -q origin master
  W_HEAD="$(git -C "$W_CODE" rev-parse HEAD)"
}

record_remotes() {
  W_UP_SHA="$(git -C "$W_UP" rev-parse master)"
  W_FORK_SHA="$(git -C "$W_FORKREMOTE" rev-parse master)"
}

assert_remotes() {
  _assert "$1: origin bare unchanged" test "$(git -C "$W_FORKREMOTE" rev-parse master)" = "$W_FORK_SHA"
  _assert "$1: upstream bare unchanged" test "$(git -C "$W_UP" rev-parse master)" = "$W_UP_SHA"
}

assert_no_key() {
  local key
  key="$(tr -d '\r\n' <"$W_LIB/data/access.key")"
  [[ -n "$key" ]] || { echo "FAIL $1: empty access key" >&2; VL_FAIL=$((VL_FAIL + 1)); return 0; }
  if grep -F -q -e "$key" "$VL_ROOT/last.out"; then
    echo "FAIL $1: access key appeared in the log" >&2
    VL_FAIL=$((VL_FAIL + 1))
  else
    echo "OK   $1: access key absent from the log"
    VL_PASS=$((VL_PASS + 1))
  fi
}

# Extra VAR=value arguments are visible only to this run. The command itself
# always starts in /tmp, so the script must not depend on the caller's cwd.
run_update() {
  (
    cd /tmp
    # shellcheck disable=SC2086
    env \
      FACET_ORCH_WORKTREE="$W_PREP" \
      FACET_ORCH_SNAPSHOT_DEST="$W_SNAP" \
      FACET_ORCH_REBUILD_CMD="$REBUILD" \
      ${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"} \
      bash "$UPDATE" --code "$W_CODE" --root "$W_LIB" --bundle "$W_APP" "$@"
  )
}

run_with() {
  local -a extra=()
  while [[ $# -gt 0 && "$1" == *=* && "$1" != --* ]]; do
    extra+=("$1")
    shift
  done
  (
    if [[ ${#extra[@]} -gt 0 ]]; then
      EXTRA_ENV=("${extra[@]}")
    fi
    run_update "$@"
  )
}

wait_for() {
  local file="$1" text="$2" i
  for ((i = 0; i < 400; i++)); do
    if grep -F -q "$text" "$file" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  echo "---- $file ----" >&2
  cat "$file" >&2 || true
  return 1
}

same_pid() { test "$(vl_server_pid "$W_PORT")" = "$W_PID"; }
same_head() { test "$(git -C "$W_CODE" rev-parse HEAD)" = "$W_HEAD"; }
no_listener() { test -z "$(vl_server_pid "$W_PORT")"; }

echo "=== nothing to integrate ==="
build_world nothing
record_remotes
_assert "nothing: exits 0" _status_log 0 run_update
_assert "nothing: says so" _says "Rien à intégrer"
_assert "nothing: Facet was not stopped" _says "Facet n'a pas été arrêté"
_assert "nothing: server still up" same_pid
_assert "nothing: HEAD unchanged" same_head
_assert "nothing: no snapshot" test ! -e "$W_SNAP"
_assert "nothing: no worktree" test ! -e "$W_PREP"
_assert "nothing: no default snapshot dir" test ! -d "$HOME/.local/share/facet/snapshots"
assert_remotes nothing
assert_no_key nothing

echo "=== clean update keeps the fork addition ==="
build_world clean
printf 'v2\n' >"$W_UPWORK/VERSION"
printf 'two\n' >"$W_UPWORK/client/src/app.txt"
printf 'from-upstream\n' >"$W_UPWORK/upstream-only.txt"
publish_upstream "upstream feature"
record_remotes
_assert "clean: exits 0" _status_log 0 run_update
_assert "clean: bilan" _says "mise à jour terminée, aucun push"
_assert "clean: skip install" _says "skip_install=1"
_assert "clean: fork file remains" test "$(cat "$W_CODE/fork-only.txt")" = "fork-only"
_assert "clean: upstream file arrived" test -f "$W_CODE/upstream-only.txt"
_assert "clean: old commit is an ancestor" git -C "$W_CODE" merge-base --is-ancestor "$W_HEAD" HEAD
_assert "clean: result is a merge" test "$(git -C "$W_CODE" rev-list --parents -n 1 HEAD | wc -w | tr -d ' ')" = 3
_assert "clean: HEAD is not upstream" test "$(git -C "$W_CODE" rev-parse HEAD)" != "$(git -C "$W_CODE" rev-parse upstream/master)"
_assert "clean: bundle commit matches HEAD" \
  test "$(/usr/libexec/PlistBuddy -c 'Print :FacetBuildCommit' "$W_APP/Contents/Info.plist")" = "$(git -C "$W_CODE" rev-parse HEAD)"
_assert "clean: served version" test "$(vl_state_field "$W_PORT" version "$W_LIB")" = "v2"
_assert "clean: served client" test "$(vl_state_field "$W_PORT" client "$W_LIB")" = "v2"
_assert "clean: server pid changed" test "$(vl_server_pid "$W_PORT")" != "$W_PID"
_assert "clean: previous bundle removed" test ! -e "$W_APP.previous"
_assert "clean: journal removed" test ! -f "$W_CODE/.git/facet-update/journal"
_assert "clean: state removed" test ! -f "$W_CODE/.git/facet-orch/state"
_assert "clean: snapshot complete" test -f "$W_SNAP/COMPLETE"
assert_remotes clean
assert_no_key clean

echo "=== conflict then abort ==="
build_world conflict-abort
printf 'line1\nfork-edit\nline3\n' >"$W_CODE/README"
publish_fork "fork readme"
printf 'line1\nupstream-edit\nline3\n' >"$W_UPWORK/README"
publish_upstream "upstream readme"
record_remotes
_assert "abort: conflict exits 3" _status_log 3 run_update
_assert "abort: offers continue" _says "--continue"
_assert "abort: offers abort" _says "--abort"
_assert "abort: markers kept" grep -q '^<<<<<<<' "$W_PREP/README"
_assert "abort: server still up" same_pid
_assert "abort: HEAD unchanged" same_head
_assert "abort: abandons" _status_log 0 run_update --abort
_assert "abort: worktree gone" test ! -e "$W_PREP"
_assert "abort: snapshot kept" test -f "$W_SNAP/COMPLETE"
_assert "abort: server still up after abort" same_pid
_assert "abort: HEAD still the fork" same_head
assert_remotes "abort"
assert_no_key "abort"

echo "=== conflict then continue ==="
build_world conflict-continue
printf 'line1\nfork-edit\nline3\n' >"$W_CODE/README"
publish_fork "fork readme"
printf 'line1\nupstream-edit\nline3\n' >"$W_UPWORK/README"
publish_upstream "upstream readme"
record_remotes
_assert "continue: conflict exits 3" _status_log 3 run_update
_assert "continue: server still up" same_pid
printf 'line1\nupstream-edit\nfork-edit\nline3\n' >"$W_PREP/README"
git -C "$W_PREP" add README
_assert "continue: resumes" _status_log 0 run_update --continue
_assert "continue: fork line kept" grep -q 'fork-edit' "$W_CODE/README"
_assert "continue: upstream line kept" grep -q 'upstream-edit' "$W_CODE/README"
_assert "continue: fork file remains" test -f "$W_CODE/fork-only.txt"
_assert "continue: merge" test "$(git -C "$W_CODE" rev-list --parents -n 1 HEAD | wc -w | tr -d ' ')" = 3
_assert "continue: server restarted" test -n "$(vl_server_pid "$W_PORT")" -a "$(vl_server_pid "$W_PORT")" != "$W_PID"
assert_remotes continue
assert_no_key continue

echo "=== local modifications ==="
build_world dirty
printf 'local\n' >"$W_CODE/dirty.txt"
record_remotes
_assert "dirty: exits 2" _status_log 2 run_update
_assert "dirty: says so" _says "Modifications locales"
_assert "dirty: server still up" same_pid
_assert "dirty: file kept" test -f "$W_CODE/dirty.txt"
_assert "dirty: no worktree" test ! -e "$W_PREP"
assert_remotes dirty

echo "=== snapshot failure ==="
build_world snap-fail
printf 'later\n' >"$W_UPWORK/later.txt"
publish_upstream "later"
mkdir -p "$W_SNAP"
record_remotes
_assert "snapshot: exits 1" _status_log 1 run_update
_assert "snapshot: server still up" same_pid
_assert "snapshot: HEAD unchanged" same_head
_assert "snapshot: no worktree" test ! -e "$W_PREP"
assert_remotes snapshot

echo "=== verification failure ==="
build_world verify-fail
printf 'fail\n' >"$W_CODE/FAIL_VERIFY"
publish_fork "fail verify"
printf 'later\n' >"$W_UPWORK/later.txt"
publish_upstream "later"
record_remotes
_assert "verify: exits 1" _status_log 1 run_update
_assert "verify: preparation failed" _says "La préparation a échoué"
_assert "verify: server still up" same_pid
_assert "verify: HEAD unchanged" same_head
_assert "verify: worktree removed" test ! -e "$W_PREP"
assert_remotes verify

echo "=== two invocations ==="
build_world two
printf 'later\n' >"$W_UPWORK/later.txt"
publish_upstream "later"
block="$W_DIR/block"
touch "$block"
two_log="$W_DIR/first.out"
run_with FACET_ORCH_FAILPOINT=before-switch "FACET_ORCH_BLOCK_FILE=$block" >"$two_log" 2>&1 &
two_pid=$!
_assert "two: first is waiting" wait_for "$two_log" "En attente"
_assert "two: second is refused" _status_log 1 run_update
_assert "two: says an update is running" _says "déjà en cours"
rm -f "$block"
set +e
wait "$two_pid"
two_rc=$?
set -e
_assert "two: first stops at the failpoint" test "$two_rc" -eq 1
_assert "two: failpoint is before the quit" grep -q "Interruption simulée (before-switch)" "$two_log"
_assert "two: server still up" same_pid
_assert "two: HEAD unchanged" same_head

echo "=== switch failure then resume ==="
build_world switch-resume
printf 'switched\n' >"$W_UPWORK/switched.txt"
publish_upstream "switch"
record_remotes
_assert "switch: after-stop exits 1" _status_log 1 run_with FACET_UPDATE_FAILPOINT=after-stop
_assert "switch: journal exists" test -f "$W_CODE/.git/facet-update/journal"
_assert "switch: viewer stopped" no_listener
_assert "switch: plain start is refused" _status_log 1 \
  env FACET_INSTALL_ROOT="$W_LIB" bash "$SCRIPT_DIR/launch-facet.sh" run
_assert "switch: resume completes" _status_log 0 run_update --resume
_assert "switch: new file served by git" test -f "$W_CODE/switched.txt"
_assert "switch: fork file remains" test -f "$W_CODE/fork-only.txt"
_assert "switch: journal removed" test ! -f "$W_CODE/.git/facet-update/journal"
_assert "switch: server is back" test -n "$(vl_server_pid "$W_PORT")"
assert_remotes switch
assert_no_key switch

echo "=== kill after the switch, then resume ==="
build_world crash
printf 'crashed\n' >"$W_UPWORK/crashed.txt"
publish_upstream "crash"
record_remotes
set +e
run_with FACET_ORCH_CRASH=1 FACET_ORCH_FAILPOINT=after-switch >"$VL_ROOT/last.out" 2>&1
crash_rc=$?
set -e
_assert "crash: process was killed" test "$crash_rc" -eq 137
_assert "crash: journal remains" test -f "$W_CODE/.git/facet-update/journal"
_assert "crash: lock owner is dead" bash -c '! kill -0 "$(tr -d "[:space:]" <"$1")" 2>/dev/null' _ "$W_CODE/.git/facet-orch.lock.d/owner.pid"
_assert "crash: resume reclaims and finishes" _status_log 0 run_update --resume
_assert "crash: new file is in the tree" test -f "$W_CODE/crashed.txt"
_assert "crash: fork file remains" test -f "$W_CODE/fork-only.txt"
_assert "crash: journal removed" test ! -f "$W_CODE/.git/facet-update/journal"
_assert "crash: server is back" test -n "$(vl_server_pid "$W_PORT")"
assert_remotes crash
assert_no_key crash

echo "=== install failure ==="
build_world install-fail
printf 'installed\n' >"$W_UPWORK/installed.txt"
publish_upstream "install"
record_remotes
_assert "install: exits 1" _status_log 1 run_with FACET_ORCH_REBUILD_FAIL=1
_assert "install: skip install was passed" _says "skip_install=1"
_assert "install: code came back" _says "Code et client sont revenus"
_assert "install: venv was not changed" _says "Le venv n'a pas été modifié"
_assert "install: no guaranteed-rollback claim" _lacks_file 'intégral garanti' "$VL_ROOT/last.out"
_assert "install: HEAD is the old commit" same_head
_assert "install: marker restored" grep -q '^old$' "$W_APP/Contents/marker"
_assert "install: viewer stays down" no_listener
_assert "install: journal removed" test ! -f "$W_CODE/.git/facet-update/journal"
assert_remotes install

echo "=== bundle commit mismatch ==="
build_world bad-bundle
printf 'bad\n' >"$W_UPWORK/bad.txt"
publish_upstream "bad bundle"
record_remotes
_assert "bundle: exits 1" _status_log 1 run_with FACET_ORCH_REBUILD_BAD_COMMIT=1
_assert "bundle: names the embedded commit" _says "le bundle embarque"
_assert "bundle: HEAD is the old commit" same_head
_assert "bundle: marker restored" grep -q '^old$' "$W_APP/Contents/marker"
_assert "bundle: viewer stays down" no_listener
assert_remotes bundle

echo "=== dependency change is outside the transaction ==="
build_world deps
printf 'changed==2\n' >"$W_UPWORK/requirements.txt"
publish_upstream "deps"
record_remotes
_assert "deps: exits 1" _status_log 1 run_with FACET_ORCH_REBUILD_FAIL=1
_assert "deps: install.sh would have run" _says "skip_install=0"
_assert "deps: packages are not restored" _says "ne restaure pas les paquets"
_assert "deps: freeze is not a verified restore" _says "n'est pas une restauration vérifiée"
_assert "deps: no guaranteed-rollback claim" _lacks_file 'intégral garanti' "$VL_ROOT/last.out"
_assert "deps: HEAD is the old commit" same_head
_assert "deps: requirements unchanged on disk" grep -q '^base==1$' "$W_CODE/requirements.txt"
_assert "deps: database.py was not run" test ! -f "$W_CODE/MIGRATED"
_assert "deps: viewer stays down" no_listener
assert_remotes deps

echo "=== schema change stops, then rollback still works ==="
build_world schema
printf 'SCHEMA_VERSION = 2\nMIGRATIONS = []\n' >"$W_UPWORK/db/schema.py"
publish_upstream "schema"
record_remotes
_assert "schema: stops before the switch" _status_log 4 run_update
_assert "schema: names the versions" _says "SCHEMA_VERSION 1 → 2"
_assert "schema: no migration was started" _says "Aucune migration n'a été lancée"
_assert "schema: Facet was not stopped" _says "Facet n'a pas été arrêté"
_assert "schema: names the decision" _says "--acknowledge-migration"
_assert "schema: names database.py" _says "database.py"
_assert "schema: names the database" _says "$W_LIB/data/photo_scores.db"
_assert "schema: server still up" same_pid
_assert "schema: HEAD unchanged" same_head
_assert "schema: a second run still stops" _status_log 4 run_update
_assert "schema: server still up after the second stop" same_pid
_assert "schema: acknowledgement switches without starting" _status_log 0 run_update --acknowledge-migration
_assert "schema: not relaunched" _says "Facet non relancé"
_assert "schema: journal kept" test -f "$W_CODE/.git/facet-update/journal"
_assert "schema: previous bundle kept" test -f "$W_APP.previous/Contents/marker"
_assert "schema: new schema is on disk" grep -q 'SCHEMA_VERSION = 2' "$W_CODE/db/schema.py"
_assert "schema: fork file remains" test -f "$W_CODE/fork-only.txt"
_assert "schema: database.py was not run" test ! -f "$W_CODE/MIGRATED"
_assert "schema: viewer is down" no_listener
_assert "schema: a later run does not start Facet" _status_log 1 run_update
_assert "schema: later run offers rollback" _says "--rollback"
_assert "schema: still no migration" test ! -f "$W_CODE/MIGRATED"
_assert "schema: rollback" _status_log 0 run_update --rollback
_assert "schema: HEAD is the old commit" same_head
_assert "schema: old schema restored" grep -q 'SCHEMA_VERSION = 1' "$W_CODE/db/schema.py"
_assert "schema: marker restored" grep -q '^old$' "$W_APP/Contents/marker"
_assert "schema: journal gone" test ! -f "$W_CODE/.git/facet-update/journal"
_assert "schema: still no migration after rollback" test ! -f "$W_CODE/MIGRATED"
_assert "schema: viewer stays down" no_listener
assert_remotes schema
assert_no_key schema

echo "=== wrong branch and missing remote ==="
build_world branch
git -C "$W_CODE" checkout -q -b other
_assert "branch: refused" _status_log 1 run_update
_assert "branch: names master" _says "pas master"
_assert "branch: server still up" same_pid
build_world noremote
git -C "$W_CODE" remote remove upstream
_assert "remote: refused" _status_log 1 run_update
_assert "remote: names upstream" _says "remote absent: upstream"
_assert "remote: server still up" same_pid

echo "=== configuration, without touching the real clone ==="
cfg="$VL_ROOT/cfg"
other="$VL_ROOT/other-code"
lib="$VL_ROOT/cfg-lib"
mkdir -p "$HOME/.config/facet" "$other" "$lib" "$cfg"
printf 'FACET_INSTALL_ROOT="%s"\n' "$lib" >"$HOME/.config/facet/install.env"
cat >"$lib/install.env" <<EOF
FACET_INSTALL_ROOT="$lib"
FACET_CODE="$other"
FACET_PORT=5999
FACET_HOST=127.0.0.1
EOF
chmod 600 "$lib/install.env" "$HOME/.config/facet/install.env"
_assert "config: refuses a code that is not this command" _status_log 1 bash "$UPDATE"
_assert "config: names the configured code" _says "le code configuré est $(physical "$other")"
_assert "config: says nothing was modified" _says "Rien n'a été modifié."
mkdir -p "$cfg/elsewhere"
printf 'FACET_INSTALL_ROOT="%s"\n' "$cfg/elsewhere" >"$HOME/.config/facet/install.env"
_assert "config: exported root must match the file" _status_log 1 \
  env FACET_INSTALL_ROOT="$lib" bash "$UPDATE"
_assert "config: names the disagreement" _says "ne désignent pas la même bibliothèque"
_assert "config: user Applications is refused" _status_log 1 \
  bash "$UPDATE" --code "$other" --root "$lib" --bundle "$HOME/Applications/Facet.app"
_assert "config: says so" _says "aucun déploiement dans ~/Applications"

echo "=== resolved paths, then stop before git ==="
build_world resolve
_assert "resolve: stops before git" _status_log 1 run_with FACET_ORCH_FAILPOINT=after-resolve
_assert "resolve: prints the library" _says "Résolu : root=$(physical "$W_LIB") code=$(physical "$W_CODE")"
_assert "resolve: does not fetch" _lacks_file 'Récupération de upstream' "$VL_ROOT/last.out"
_assert "resolve: server still up" same_pid
_assert "resolve: HEAD unchanged" same_head

echo "=== the command itself does not push or replace the branch ==="
_assert "script: no git push command" _lacks_file '^[[:space:]]*git .*push' "$UPDATE"
_assert "script: no hard reset" _lacks_file 'reset --hard' "$UPDATE"
_assert "script: no checkout of upstream" _lacks_file 'checkout .*upstream' "$UPDATE"
_assert "real HEAD unchanged" test "$(git -C "$REAL_REPO" rev-parse HEAD)" = "$REAL_HEAD"
_assert "real upstream ref unchanged" test "$(git -C "$REAL_REPO" rev-parse upstream/master 2>/dev/null || true)" = "$REAL_UPSTREAM"
_assert "real worktree unchanged" test "$(git -C "$REAL_REPO" status --porcelain)" = "$REAL_STATUS"
_assert "no default worktree" test ! -e "$HOME/.local/share/facet/update-worktree"

vl_finish
