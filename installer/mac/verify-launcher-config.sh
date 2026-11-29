#!/usr/bin/env bash
# Checks launcher path resolution without a library, a viewer, or personal paths.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/facet-launcher-config.XXXXXX")"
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
    echo "FAIL $name"
    FAIL=$((FAIL + 1))
  fi
}

mkdir -p "$ROOT/data" "$ROOT/config"
# No FACET_CODE: a checkout must detect the repository that holds these scripts.
cat >"$ROOT/install.env" <<EOF
FACET_PORT=5001
EOF

detected="$(
  FACET_INSTALL_ROOT="$ROOT" DB_PATH="/tmp/should-be-ignored" \
    bash -c 'set -euo pipefail; . "$1"; printf "%s" "$FACET_CODE"' _ "$SCRIPT_DIR/facet-env.sh"
)"
_assert "checkout detects FACET_CODE" test "$detected" = "$REPO"

db_default="$(
  FACET_INSTALL_ROOT="$ROOT" DB_PATH="/tmp/should-be-ignored" \
    bash -c 'set -euo pipefail; . "$1"; printf "%s" "$DB_PATH"' _ "$SCRIPT_DIR/facet-env.sh"
)"
_assert "unset DB_PATH uses photo_scores.db" test "$db_default" = "$ROOT/data/photo_scores.db"
_assert "shell DB_PATH is not inherited" test "$db_default" != "/tmp/should-be-ignored"

cat >"$ROOT/install.env" <<EOF
FACET_CODE="/tmp/facet-explicit-clone"
DB_PATH="$ROOT/data/custom.db"
EOF
explicit="$(
  FACET_INSTALL_ROOT="$ROOT" \
    bash -c 'set -euo pipefail; . "$1"; printf "%s\n%s" "$FACET_CODE" "$DB_PATH"' _ "$SCRIPT_DIR/facet-env.sh"
)"
_assert "install.env FACET_CODE wins" test "$(printf '%s' "$explicit" | head -1)" = "/tmp/facet-explicit-clone"
_assert "install.env DB_PATH wins" test "$(printf '%s' "$explicit" | tail -1)" = "$ROOT/data/custom.db"

ALONE="$ROOT/alone"
mkdir -p "$ALONE"
cp "$SCRIPT_DIR/facet-env.sh" "$ALONE/facet-env.sh"
cat >"$ROOT/install.env" <<EOF
FACET_PORT=5001
EOF
set +e
FACET_INSTALL_ROOT="$ROOT" bash -c 'set -euo pipefail; . "$1"' _ "$ALONE/facet-env.sh" >/dev/null 2>"$ROOT/alone.err"
alone_rc=$?
set -e
_assert "copied script without FACET_CODE fails" test "$alone_rc" -ne 0
_lacks() { ! grep -q "$1" "$2"; }
_assert "failure does not mention a personal home path" _lacks 'Documents/2-DEV/facet' "$ROOT/alone.err"
_assert "script has no personal clone default" _lacks 'Documents/2-DEV/facet' "$SCRIPT_DIR/facet-env.sh"

echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
