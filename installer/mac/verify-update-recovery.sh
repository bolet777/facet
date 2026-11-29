#!/usr/bin/env bash
# switch-update.sh leaves either the old consistent version, the new consistent
# version, or an explicit stop that --resume or --rollback verifiably recovers.
# Faults are injected at each step, including a SIGKILL that runs no trap. After
# each one the check reads the commit, the content of client/dist, the server and
# whether recovery works. Temporary clones, libraries and ports only: the installed
# app, the real library and port 5001 are never touched.
#
# Usage: verify-update-recovery.sh [all|base|after-merge|mid-swap|before-validate|recover|local]
# The groups exist so CI can run them as parallel jobs: each launcher call costs
# several seconds on a hosted runner.
set -euo pipefail

VL_PREFIX=facet-update-recovery
# shellcheck source=verify-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/verify-lib.sh"
SCRIPT_DIR="$VL_SCRIPT_DIR"
PREPARE="$SCRIPT_DIR/prepare-update.sh"
SWITCH="$SCRIPT_DIR/switch-update.sh"
LAUNCH="$SCRIPT_DIR/launch-facet.sh"

# `npm ci && npm run build`: the one tool prepare-update.sh runs for a client change.
# The stand-in writes a dist (index.html from VERSION plus 40 chunks) like the real one.
mkdir -p "$VL_ROOT/bin"
cat >"$VL_ROOT/bin/npm" <<'SH'
#!/usr/bin/env bash
case "$1" in
  ci) exit 0 ;;
  run)
    mkdir -p dist/client/browser
    cp ../VERSION dist/client/browser/index.html
    for i in $(seq 1 40); do printf 'new-%s\n' "$i" >"dist/client/browser/chunk-$i.js"; done
    ;;
esac
SH
chmod +x "$VL_ROOT/bin/npm"
export PATH="$VL_ROOT/bin:$PATH"

tree_hash() { # DIR, independent of the script under test
  python3 - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
if not os.path.isdir(root):
    print("absent")
    raise SystemExit
h = hashlib.sha256()
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    for name in sorted(filenames):
        path = os.path.join(dirpath, name)
        h.update(os.path.relpath(path, root).encode() + b"\0")
        with open(path, "rb") as fh:
            h.update(fh.read())
        h.update(b"\0")
print(h.hexdigest())
PY
}

# build_world NAME : a served fork clone at v1 with a built v1 client, a prepared v2
# worktree (prepare-update.sh, real) with a built v2 client, and a temporary viewer.
build_world() {
  W_DIR="$VL_ROOT/$1"
  mkdir -p "$W_DIR"
  local up="$W_DIR/upstream.git" side="$W_DIR/side"
  git init -q --bare "$up"
  git init -q "$side"
  git -C "$side" symbolic-ref HEAD refs/heads/master
  vl_write_stub_viewer "$side"
  printf 'v1\n' >"$side/VERSION"
  printf 'readme\n' >"$side/README"
  mkdir -p "$side/client/src"
  printf '{}\n' >"$side/client/package.json"
  printf 'one\n' >"$side/client/src/app.txt"
  printf 'dist/\n' >"$side/.gitignore"
  git -C "$side" add -A
  git -C "$side" commit -q -m "v1"
  git -C "$side" remote add origin "$up"
  git -C "$side" push -q origin master

  W_CODE="$W_DIR/code"
  git clone -q "$up" "$W_CODE"
  git -C "$W_CODE" remote rename origin upstream
  W_CODE="$(physical "$W_CODE")"
  W_DIST="$W_CODE/client/dist/client/browser"
  mkdir -p "$W_DIST"
  printf 'v1\n' >"$W_DIST/index.html"
  local i
  for i in $(seq 1 40); do printf 'old-%s\n' "$i" >"$W_DIST/chunk-$i.js"; done
  W_BASE="$(git -C "$W_CODE" rev-parse HEAD)"
  W_OLD_HASH="$(tree_hash "$W_CODE/client/dist")"

  printf 'v2\n' >"$side/VERSION"
  printf 'two\n' >"$side/client/src/app.txt"
  printf 'update\n' >"$side/update.txt"
  git -C "$side" add -A
  git -C "$side" commit -q -m "v2"
  git -C "$side" push -q origin master

  W_PORT="$(free_port)"
  W_LIB="$W_DIR/library"
  vl_write_library "$W_LIB" "$W_CODE" "$W_PORT"
  vl_make_db "$W_LIB/data/photo_scores.db" seed
  W_PREP="$W_DIR/prepared"
  bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP" --verify-cmd "true" >/dev/null
  W_TARGET="$(git -C "$W_PREP" rev-parse HEAD)"
  W_NEW_HASH="$(tree_hash "$W_PREP/client/dist")"
  W_TXN="$(git -C "$W_CODE" rev-parse --absolute-git-dir)/facet-update"
  W_ARGS=(--code "$W_CODE" --prepared "$W_PREP" --root "$W_LIB")
  W_RARGS=(--code "$W_CODE" --root "$W_LIB")
  FACET_INSTALL_ROOT="$W_LIB" bash "$LAUNCH" run
  W_PID="$(vl_server_pid "$W_PORT")"
}

# classify : old | new | mixed(...), from the commit, VERSION and the content of client/dist
classify() {
  local head ver idx hash
  head="$(git -C "$W_CODE" rev-parse HEAD)"
  ver="$(cat "$W_CODE/VERSION")"
  idx="$(cat "$W_DIST/index.html" 2>/dev/null || echo none)"
  hash="$(tree_hash "$W_CODE/client/dist")"
  if [[ "$head" == "$W_BASE" && "$ver" == v1 && "$idx" == v1 && "$hash" == "$W_OLD_HASH" ]]; then
    echo old
  elif [[ "$head" == "$W_TARGET" && "$ver" == v2 && "$idx" == v2 && "$hash" == "$W_NEW_HASH" ]]; then
    echo new
  else
    echo "mixed(head=${head:0:7} version=$ver client=$idx dist=${hash:0:7})"
  fi
}

server_down() { test -z "$(vl_server_pid "$W_PORT")"; }
journal_present() { test -f "$W_TXN/journal"; }
txn_clean() { test ! -e "$W_TXN/journal" -a ! -e "$W_TXN/client.next" -a ! -e "$W_TXN/client.prev" -a ! -e "$W_TXN/client.prev.absent"; }

# serves LABEL EXPECTED(v1|v2) : the launcher starts, and what it serves matches the commit
serves() {
  local label="$1" want="$2" port="$W_PORT"
  if ! FACET_INSTALL_ROOT="$W_LIB" bash "$LAUNCH" run >/dev/null 2>&1; then
    _assert "$label: the launcher starts the recovered version" false
    return 0
  fi
  _assert "$label: it serves the $want code" test "$(vl_state_field "$port" version "$W_LIB")" = "$want"
  _assert "$label: it serves the $want client" test "$(vl_state_field "$port" client "$W_LIB")" = "$want"
  _assert "$label: the access gate is on" test "$(vl_state_field "$port" gated "$W_LIB")" = True
  FACET_INSTALL_ROOT="$W_LIB" bash "$LAUNCH" stop >/dev/null 2>&1
}

launcher_refuses() { # LABEL
  _assert "$1: the launcher refuses to start the mixed combination" _status 1 \
    env FACET_INSTALL_ROOT="$W_LIB" bash "$LAUNCH" run
  _assert "$1: refusal started nothing" server_down
}

# interrupt LABEL FAILPOINT [kill] : run the switch with a fault; it must not succeed
interrupt() {
  local label="$1" fp="$2" mode="${3:-exit}" crash=""
  [[ "$mode" == kill ]] && crash=1
  _assert "$label: the injected $fp ($mode) interrupts the switch" _status_log_env \
    "$fp" "$crash" bash "$SWITCH" "${W_ARGS[@]}"
}
_status_log_env() { # FAILPOINT CRASH cmd...  : non-zero exit (or SIGKILL) expected
  local fp="$1" crash="$2"
  shift 2
  set +e
  FACET_UPDATE_FAILPOINT="$fp" FACET_UPDATE_CRASH="$crash" "$@" >"$VL_ROOT/last.out" 2>&1
  local rc=$?
  set -e
  [[ "$rc" -ne 0 ]]
}

group_base() {
  echo "=== S0: an uninterrupted switch ==="
  build_world s0
  _assert "S0: switch succeeds" _status_log 0 bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S0: new version, code and client" test "$(classify)" = new
  _assert "S0: viewer stopped" server_down
  _assert "S0: transaction state removed" txn_clean
  _assert "S0: no journal left" test ! -f "$W_TXN/journal"
  _assert "S0: prepared worktree removed" test ! -e "$W_PREP"
  serves "S0" v2

  echo "=== S1: the client cannot be staged (real copy failure) — before anything is stopped ==="
  build_world s1
  chmod 000 "$W_PREP/client/dist/client/browser/chunk-7.js"
  _assert "S1: an unreadable client file refuses the switch" _status_log 1 bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S1: it says nothing was modified" _says "Rien n'a été modifié"
  _assert "S1: old version, code and client" test "$(classify)" = old
  _assert "S1: the viewer was never stopped" test "$(vl_server_pid "$W_PORT")" = "$W_PID"
  _assert "S1: no transaction state left" txn_clean
  chmod 644 "$W_PREP/client/dist/client/browser/chunk-7.js"
  _assert "S1: after the fix, the same preparation switches" _status 0 bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S1: new version" test "$(classify)" = new

  echo "=== S1b: a crash while staging the client (SIGKILL, partial copy) ==="
  build_world s1b
  interrupt "S1b" copy-client kill
  _assert "S1b: old version, code and client" test "$(classify)" = old
  _assert "S1b: the viewer was never stopped" test "$(vl_server_pid "$W_PORT")" = "$W_PID"
  _assert "S1b: no journal: nothing to recover" test ! -f "$W_TXN/journal"
  _assert "S1b: a retry discards the partial staging and switches" _status 0 bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S1b: new version" test "$(classify)" = new

  echo "=== S1c: a staged copy that differs from the prepared client is refused ==="
  build_world s1c
  _assert "S1c: refused" _status_log_env stage-corrupt "" bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S1c: old version, code and client" test "$(classify)" = old
  _assert "S1c: the viewer was never stopped" test "$(vl_server_pid "$W_PORT")" = "$W_PID"
  _assert "S1c: no transaction state left" txn_clean

  echo "=== S2: interrupted after the viewer stopped (nothing modified yet — not a rollback test) ==="
  build_world s2
  interrupt "S2" after-stop
  _assert "S2: old version, code and client" test "$(classify)" = old
  _assert "S2: viewer stopped" server_down
  _assert "S2: a journal records the switch" journal_present
  _assert "S2: the plain command refuses and points at --resume" _status_log 1 bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S2: refusal names --resume" _says "--resume"
  launcher_refuses "S2"
  _assert "S2: --resume completes" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S2: new version" test "$(classify)" = new
  _assert "S2: journal and staging cleared" txn_clean
  serves "S2 resumed" v2

  build_world s2b
  interrupt "S2b" after-stop
  _assert "S2b: --rollback discards the staged update" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S2b: old version, code and client" test "$(classify)" = old
  _assert "S2b: journal and staging cleared" txn_clean
  _assert "S2b: the prepared worktree and receipt are kept for a retry" test -f "$W_PREP.ready" -a -d "$W_PREP"
  serves "S2b rolled back" v1
  _assert "S2b: the kept preparation switches afterwards" _status 0 bash "$SWITCH" "${W_ARGS[@]}"
  _assert "S2b: new version" test "$(classify)" = new

}

# Real modifications of the code ARE made from here on, so each is recovered both ways.
group_fp() { # FAILPOINT
  local fp="$1" mode tag state
  for mode in exit kill; do
    tag="$fp/$mode"
    echo "=== $tag: interrupted after the code or client changed ==="
    build_world "r-$fp-$mode-resume"
    interrupt "$tag" "$fp" "$mode"
    state="$(classify)"
    case "$fp" in
      before-validate) _assert "$tag: the interrupted state is the new version, not yet validated" test "$state" = new ;;
      *) _assert "$tag: the interrupted state is explicitly mixed (not silently old or new)" \
           test "${state%%(*}" = mixed ;;
    esac
    _assert "$tag: viewer stopped" server_down
    _assert "$tag: a journal makes it recoverable" journal_present
    _assert "$tag: the plain command refuses to run again" _status 1 bash "$SWITCH" "${W_ARGS[@]}"
    launcher_refuses "$tag"
    _assert "$tag: --resume completes" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --resume
    _assert "$tag: resumed to the new version, code and client" test "$(classify)" = new
    _assert "$tag: staging and journal cleared" txn_clean
    _assert "$tag: the prepared worktree is gone" test ! -e "$W_PREP"
    serves "$tag resumed" v2

    build_world "r-$fp-$mode-rollback"
    interrupt "$tag" "$fp" "$mode"
    _assert "$tag: --rollback restores" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --rollback
    _assert "$tag: rolled back to the old version, code and client" test "$(classify)" = old
    _assert "$tag: staging and journal cleared after rollback" txn_clean
    _assert "$tag: the preparation is kept for a retry" test -d "$W_PREP" -a -f "$W_PREP.ready"
    serves "$tag rolled back" v1
  done
}

group_recover() {
  echo "=== S6: interruptions during recovery itself ==="
  build_world s6a
  interrupt "S6a" after-merge
  _assert "S6a: --resume interrupted mid-swap" _status_log_env mid-swap "" bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S6a: still recoverable" journal_present
  _assert "S6a: --resume interrupted again before validation (SIGKILL)" _status_log_env before-validate 1 \
    bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S6a: the third --resume completes" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S6a: new version" test "$(classify)" = new
  _assert "S6a: staging and journal cleared" txn_clean
  serves "S6a" v2

  build_world s6b
  interrupt "S6b" before-validate
  _assert "S6b: --rollback interrupted between the code and the client" \
    _status_log_env rollback-mid "" bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S6b: that state is explicitly mixed" test "$(classify | sed 's/(.*//')" = mixed
  _assert "S6b: still journalled" journal_present
  launcher_refuses "S6b"
  _assert "S6b: the second --rollback completes" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S6b: old version" test "$(classify)" = old
  _assert "S6b: staging and journal cleared" txn_clean
  serves "S6b" v1

  build_world s6c
  interrupt "S6c" before-validate
  _assert "S6c: --rollback interrupted (SIGKILL) between the code and the client" \
    _status_log_env rollback-mid 1 bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S6c: the state is mixed: old commit, new client" test "$(classify | sed 's/(.*//')" = mixed
  _assert "S6c: the direction can be reversed: --resume now completes the switch" \
    _status 0 bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S6c: new version, code and client" test "$(classify)" = new
  _assert "S6c: staging and journal cleared" txn_clean
  serves "S6c" v2

}

group_local() {
  echo "=== S7: user changes survive recovery ==="
  build_world s7a
  interrupt "S7a" after-merge
  printf 'my notes\n' >"$W_CODE/notes.txt"
  printf 'readme\nmy edit\n' >"$W_CODE/README"
  _assert "S7a: --rollback with local changes" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S7a: old commit and client" test "$(git -C "$W_CODE" rev-parse HEAD)" = "$W_BASE" -a "$(tree_hash "$W_CODE/client/dist")" = "$W_OLD_HASH"
  _assert "S7a: untracked file preserved" test "$(cat "$W_CODE/notes.txt")" = "my notes"
  _assert "S7a: tracked edit preserved" test "$(cat "$W_CODE/README")" = "$(printf 'readme\nmy edit')"
  _assert "S7a: the rolled-back code is not the new one" test ! -e "$W_CODE/update.txt"

  build_world s7b
  interrupt "S7b" after-merge
  printf 'my notes\n' >"$W_CODE/notes.txt"
  printf 'readme\nmy edit\n' >"$W_CODE/README"
  _assert "S7b: --resume with local changes" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S7b: new commit and client" test "$(git -C "$W_CODE" rev-parse HEAD)" = "$W_TARGET" -a "$(tree_hash "$W_CODE/client/dist")" = "$W_NEW_HASH"
  _assert "S7b: untracked file preserved" test "$(cat "$W_CODE/notes.txt")" = "my notes"
  _assert "S7b: tracked edit preserved" test "$(cat "$W_CODE/README")" = "$(printf 'readme\nmy edit')"

  build_world s7c
  interrupt "S7c" after-merge
  printf 'v1 hacked\n' >"$W_CODE/VERSION"
  _assert "S7c: a local edit of a file the update changed makes --rollback refuse" _status_log 1 \
    bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S7c: the refusal names the procedure" _says "--resume"
  _assert "S7c: the commit did not move" test "$(git -C "$W_CODE" rev-parse HEAD)" = "$W_TARGET"
  _assert "S7c: the local edit is intact" test "$(cat "$W_CODE/VERSION")" = "v1 hacked"
  _assert "S7c: the client was not touched by the refused rollback" \
    test "$(tree_hash "$W_CODE/client/dist")" = "$W_OLD_HASH"
  _assert "S7c: still journalled and stopped" journal_present
  _assert "S7c: --resume still completes the switch" _status 0 bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S7c: client is the new one" test "$(tree_hash "$W_CODE/client/dist")" = "$W_NEW_HASH"
  _assert "S7c: the local edit is still intact" test "$(cat "$W_CODE/VERSION")" = "v1 hacked"

  echo "=== S8: recovery refuses a state it does not recognise ==="
  build_world s8
  interrupt "S8" after-stop
  printf 'x\n' >"$W_CODE/other.txt"
  git -C "$W_CODE" add other.txt
  git -C "$W_CODE" commit -q -m "unrelated commit made during the interruption"
  W_OTHER="$(git -C "$W_CODE" rev-parse HEAD)"
  _assert "S8: --resume refuses when HEAD is neither the old nor the new commit" _status 1 bash "$SWITCH" "${W_RARGS[@]}" --resume
  _assert "S8: --rollback refuses too" _status 1 bash "$SWITCH" "${W_RARGS[@]}" --rollback
  _assert "S8: HEAD is where the user left it" test "$(git -C "$W_CODE" rev-parse HEAD)" = "$W_OTHER"
  _assert "S8: still journalled, not silently discarded" journal_present
  _assert "S8: viewer still stopped" server_down

}

case "${1:-all}" in
  base) group_base ;;
  after-merge|mid-swap|before-validate) group_fp "$1" ;;
  recover) group_recover ;;
  local) group_local ;;
  all)
    group_base
    group_fp after-merge
    group_fp mid-swap
    group_fp before-validate
    group_recover
    group_local
    ;;
  *) echo "Usage: verify-update-recovery.sh [all|base|after-merge|mid-swap|before-validate|recover|local]" >&2; exit 2 ;;
esac

_assert "switch-update.sh never resets hard or cleans" _lacks_file 'git (reset --(hard|merge|mixed|soft)|clean)|git checkout --|git stash' "$SWITCH"
vl_finish
