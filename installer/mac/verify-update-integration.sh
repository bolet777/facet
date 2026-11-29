#!/usr/bin/env bash
# prepare-update.sh integrates upstream into the FORK's current commit, in an
# isolated worktree. Temporary repositories, libraries and ports only: the served
# clone of every scenario is a throwaway one, and nothing here touches the installed
# app, the real library or port 5001.
set -euo pipefail

VL_PREFIX=facet-update-integration
# shellcheck source=verify-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/verify-lib.sh"
SCRIPT_DIR="$VL_SCRIPT_DIR"
PREPARE="$SCRIPT_DIR/prepare-update.sh"
SWITCH="$SCRIPT_DIR/switch-update.sh"

# `npm ci && npm run build` is the only external tool prepare-update.sh needs for a
# client change. This stand-in writes the dist the real build would, from VERSION.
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

# build_world NAME : an upstream bare repo, a fork bare repo (origin), and the served
# fork clone (remotes origin = fork, upstream = upstream) with one fork-only commit that
# upstream does not have. A temporary viewer serves it from a temporary library.
build_world() {
  W_DIR="$VL_ROOT/$1"
  mkdir -p "$W_DIR"
  W_UP="$W_DIR/upstream.git"
  W_FORKREMOTE="$W_DIR/fork.git"
  git init -q --bare "$W_UP"
  git init -q --bare "$W_FORKREMOTE"
  W_SIDE="$W_DIR/side"
  git init -q "$W_SIDE"
  git -C "$W_SIDE" symbolic-ref HEAD refs/heads/master
  vl_write_stub_viewer "$W_SIDE"
  printf 'line1\nshared\nline3\n' >"$W_SIDE/README"
  printf 'v1\n' >"$W_SIDE/VERSION"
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
  # The macOS integration: absent upstream, and what the default verification needs.
  mkdir -p "$W_CODE/installer/mac"
  cat >"$W_CODE/installer/mac/verify-launcher-config.sh" <<'SH'
#!/usr/bin/env bash
: >"${VERIFY_MARKER:?}"
SH
  printf 'fork-only\n' >"$W_CODE/fork-only.txt"
  git -C "$W_CODE" add -A
  git -C "$W_CODE" commit -q -m "fork: macOS integration"
  git -C "$W_CODE" push -q origin master
  W_HEAD="$(git -C "$W_CODE" rev-parse HEAD)"

  export VERIFY_MARKER="$W_DIR/verified"
  W_PORT="$(free_port)"
  W_LIB="$W_DIR/library"
  vl_write_library "$W_LIB" "$W_CODE" "$W_PORT"
  vl_make_db "$W_LIB/data/photo_scores.db" seed
  FACET_INSTALL_ROOT="$W_LIB" bash "$SCRIPT_DIR/launch-facet.sh" run
  W_PID="$(vl_server_pid "$W_PORT")"
  W_REFS="$(git ls-remote "$W_UP"; git ls-remote "$W_FORKREMOTE")"
  W_PREP="$W_DIR/prepared"
}

upstream_commit() { # FILE CONTENT MESSAGE
  printf '%s\n' "$2" >"$W_SIDE/$1"
  git -C "$W_SIDE" add -A
  git -C "$W_SIDE" commit -q -m "$3"
  git -C "$W_SIDE" push -q origin master
  W_REFS="$(git ls-remote "$W_UP"; git ls-remote "$W_FORKREMOTE")"
}

live_untouched() { # LABEL
  _assert "$1: served HEAD unchanged" test "$(git -C "$W_CODE" rev-parse HEAD)" = "$W_HEAD"
  _assert "$1: served tree clean" test -z "$(git -C "$W_CODE" status --porcelain)"
  _assert "$1: served viewer keeps its pid" test "$(vl_server_pid "$W_PORT")" = "$W_PID"
}

remotes_untouched() { # LABEL
  _assert "$1: nothing was pushed to upstream or the fork remote" \
    test "$(git ls-remote "$W_UP"; git ls-remote "$W_FORKREMOTE")" = "$W_REFS"
}

# --- A: an independent upstream commit, a fork-only commit --------------------
echo "--- A: independent upstream commit"
build_world a
upstream_commit upstream-only.txt upstream-change "upstream: independent change"
_assert "A: default prepare succeeds" _status_log 0 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP"
_assert "A: the default verification ran in the integrated tree" test -f "$VERIFY_MARKER"
_assert "A: result keeps the fork integration" test -f "$W_PREP/fork-only.txt"
_assert "A: result has the upstream change" test -f "$W_PREP/upstream-only.txt"
_assert "A: result descends from the served commit" git -C "$W_PREP" merge-base --is-ancestor "$W_HEAD" HEAD
_assert "A: result is a merge of the served commit and upstream" \
  test "$(git -C "$W_PREP" rev-list --parents -n1 HEAD | wc -w | tr -d ' ')" = 3
_assert "A: receipt names the integrated commit" \
  grep -q "^sha=$(git -C "$W_PREP" rev-parse HEAD)\$" "$W_PREP.ready"
_assert "A: no resolution left pending" test ! -e "$W_PREP.pending"
live_untouched "A prepare"
remotes_untouched "A prepare"
A_SHA="$(git -C "$W_PREP" rev-parse HEAD)"
_assert "A: the validated result switches" _status 0 bash "$SWITCH" --code "$W_CODE" --prepared "$W_PREP" --root "$W_LIB"
_assert "A: switch was a fast-forward onto the integrated commit" \
  test "$(git -C "$W_CODE" rev-parse HEAD)" = "$A_SHA"
_assert "A: served tree has both changes" test -f "$W_CODE/fork-only.txt" -a -f "$W_CODE/upstream-only.txt"
_assert "A: the old commit is an ancestor of the new one" git -C "$W_CODE" merge-base --is-ancestor "$W_HEAD" HEAD
_assert "A: switch stopped the temporary viewer" test -z "$(vl_server_pid "$W_PORT")"
remotes_untouched "A switch"

# --- B: nothing new upstream --------------------------------------------------
echo "--- B: already integrated"
build_world b
_assert "B: nothing to integrate is not an error" _status_log 0 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP"
_assert "B: it says so" _says "Rien à intégrer"
_assert "B: no worktree" test ! -e "$W_PREP"
_assert "B: no receipt" test ! -e "$W_PREP.ready"
live_untouched "B"

# --- C: a real conflict -------------------------------------------------------
echo "--- C: conflict leaves a recoverable preparation"
build_world c
printf 'line1\nfork-edit\nline3\n' >"$W_CODE/README"
git -C "$W_CODE" commit -q -am "fork: edit shared line"
git -C "$W_CODE" push -q origin master
W_HEAD="$(git -C "$W_CODE" rev-parse HEAD)"
printf 'line1\nupstream-edit\nline3\n' >"$W_SIDE/README"
git -C "$W_SIDE" commit -q -am "upstream: edit shared line"
git -C "$W_SIDE" push -q origin master
W_REFS="$(git ls-remote "$W_UP"; git ls-remote "$W_FORKREMOTE")"

_assert "C: conflict exits 3" _status_log 3 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP"
_assert "C: instructions name --continue" _says "--continue"
_assert "C: instructions name --abort" _says "--abort"
live_untouched "C conflict"
remotes_untouched "C conflict"
_assert "C: the worktree is kept with the merge in progress" test -f "$W_PREP/README"
_assert "C: conflict markers are there to resolve" grep -q '^<<<<<<<' "$W_PREP/README"
_assert "C: recoverable state is recorded" test -f "$W_PREP.pending"
_assert "C: no receipt, so no switch is possible" test ! -e "$W_PREP.ready"
_assert "C: switch refuses the unresolved preparation" _status 1 \
  bash "$SWITCH" --code "$W_CODE" --prepared "$W_PREP" --root "$W_LIB"
live_untouched "C refused switch"
_assert "C: --continue refuses unresolved files" _status_log 3 \
  bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP" --continue
_assert "C: --continue names the unresolved file" _says "README"
_assert "C: refused --continue did not erase the conflict" grep -q '^<<<<<<<' "$W_PREP/README"

printf 'line1\nfork-edit+upstream-edit\nline3\n' >"$W_PREP/README"
git -C "$W_PREP" add README
_assert "C: a failing verification after resolving is refused" _status 1 \
  bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP" --continue --verify-cmd "exit 1"
_assert "C: the resolution survives the failed verification" \
  test "$(cat "$W_PREP/README")" = "$(printf 'line1\nfork-edit+upstream-edit\nline3')"
_assert "C: the merge commit survives" git -C "$W_PREP" merge-base --is-ancestor "$W_HEAD" HEAD
_assert "C: still no receipt" test ! -e "$W_PREP.ready"
_assert "C: still recoverable" test -f "$W_PREP.pending"
live_untouched "C failed verification"
_assert "C: --continue then validates" _status_log 0 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP" --continue
_assert "C: receipt written" test -f "$W_PREP.ready"
_assert "C: pending state cleared" test ! -e "$W_PREP.pending"
_assert "C: the resolved result is a merge" \
  test "$(git -C "$W_PREP" rev-list --parents -n1 HEAD | wc -w | tr -d ' ')" = 3
live_untouched "C continue"
_assert "C: the resolved result switches" _status 0 bash "$SWITCH" --code "$W_CODE" --prepared "$W_PREP" --root "$W_LIB"
_assert "C: served README is the resolution" \
  test "$(cat "$W_CODE/README")" = "$(printf 'line1\nfork-edit+upstream-edit\nline3')"
_assert "C: served tree keeps the fork integration" test -f "$W_CODE/fork-only.txt"
remotes_untouched "C switch"

echo "--- C2: --abort is the only thing that drops a conflicted preparation"
build_world c2
printf 'line1\nfork-edit\nline3\n' >"$W_CODE/README"
git -C "$W_CODE" commit -q -am "fork: edit shared line"
W_HEAD="$(git -C "$W_CODE" rev-parse HEAD)"
printf 'line1\nupstream-edit\nline3\n' >"$W_SIDE/README"
git -C "$W_SIDE" commit -q -am "upstream: edit shared line"
git -C "$W_SIDE" push -q origin master
_assert "C2: conflict exits 3" _status 3 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP"
_assert "C2: abort succeeds" _status 0 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP" --abort
_assert "C2: worktree gone" test ! -e "$W_PREP"
_assert "C2: pending state gone" test ! -e "$W_PREP.pending"
_assert "C2: the served clone lists one worktree" test "$(git -C "$W_CODE" worktree list | wc -l | tr -d ' ')" = 1
live_untouched "C2 abort"

# --- D: verification and build failures never switch ---------------------------
echo "--- D: failed verification or build"
build_world d
upstream_commit upstream-only.txt upstream-change "upstream: independent change"
_assert "D: failed verification is refused" _status 1 \
  bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP" --verify-cmd "exit 1"
_assert "D: failed verification leaves no worktree" test ! -e "$W_PREP"
_assert "D: failed verification leaves no receipt" test ! -e "$W_PREP.ready"
_assert "D: nothing can be switched" _status 1 bash "$SWITCH" --code "$W_CODE" --prepared "$W_PREP" --root "$W_LIB"
live_untouched "D verification"

upstream_commit client/src/app.txt two "upstream: client change"
NPM_SHIM_FAIL=1 _assert "D: failed client build is refused" _status 1 \
  bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP"
_assert "D: failed build leaves no worktree" test ! -e "$W_PREP"
_assert "D: failed build leaves no receipt" test ! -e "$W_PREP.ready"
_assert "D: nothing can be switched after a failed build" \
  _status 1 bash "$SWITCH" --code "$W_CODE" --prepared "$W_PREP" --root "$W_LIB"
live_untouched "D build"
_assert "D: the same update then builds the client in the integrated tree" \
  _status 0 bash "$PREPARE" --code "$W_CODE" --dest "$W_PREP"
_assert "D: client was built in the worktree, not the served clone" \
  test -f "$W_PREP/client/dist/client/browser/index.html" -a ! -e "$W_CODE/client/dist"
live_untouched "D built"

# --- E: an unrelated history is not a conflict --------------------------------
echo "--- E: unrelated history"
build_world e
git clone -q "$W_UP" "$W_DIR/orphan"
git -C "$W_DIR/orphan" checkout -q --orphan unrelated
git -C "$W_DIR/orphan" rm -q -rf . >/dev/null
printf 'unrelated\n' >"$W_DIR/orphan/README"
git -C "$W_DIR/orphan" add README
git -C "$W_DIR/orphan" commit -q -m unrelated
git -C "$W_DIR/orphan" push -q origin HEAD:refs/heads/side
W_REFS="$(git ls-remote "$W_UP"; git ls-remote "$W_FORKREMOTE")"
git -C "$W_CODE" fetch -q upstream side
_assert "E: unrelated history is refused" _status_log 1 bash "$PREPARE" --code "$W_CODE" \
  --dest "$W_PREP" --commit "$(git -C "$W_DIR/orphan" rev-parse HEAD)"
_assert "E: it leaves nothing to resolve" test ! -e "$W_PREP" -a ! -e "$W_PREP.pending"
live_untouched "E"
remotes_untouched "E"

_assert "prepare-update.sh never pushes" _lacks_file 'git .*push' "$PREPARE"
_assert "prepare-update.sh never resets or cleans" _lacks_file 'git (reset|clean)|git checkout --' "$PREPARE"
vl_finish
