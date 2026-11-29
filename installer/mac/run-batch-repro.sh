#!/usr/bin/env bash
# One WKWebView download scenario against the stub server.
# Does not launch or quit the installed Facet.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -z "${FACET_APP:-}" ]]; then
  echo "Définissez FACET_APP vers un bundle de test (pas l'application installée)." >&2
  exit 2
fi
case "$FACET_APP" in
  /Applications/Facet.app|"$HOME/Applications/Facet.app")
    echo "Refus: ce script ne lance pas l'application installée et n'appelle pas pkill." >&2
    echo "  bash installer/mac/verify-webview-repro.sh" >&2
    exit 2
    ;;
esac
if [[ ! -x "$FACET_APP/Contents/MacOS/Facet" ]]; then
  echo "Binaire absent: $FACET_APP" >&2
  exit 2
fi

PORT="${FACET_BATCH_REPRO_PORT:-18765}"
DEST="${FACET_BATCH_REPRO_DIR:-$(mktemp -d /tmp/facet-batch-repro.XXXXXX)}"
MODE="${FACET_BATCH_REPRO_MODE:-batch}"
mkdir -p "$DEST"
LOG="${FACET_BATCH_REPRO_LOG:-/tmp/facet-batch-repro-$$.log}"
ERR="${FACET_BATCH_REPRO_ERR:-/tmp/facet-batch-repro-$$.stderr}"

cleanup() {
  [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null || true
  [[ -n "${FACET_PID:-}" ]] && kill "$FACET_PID" 2>/dev/null || true
  wait "${SERVER_PID:-}" 2>/dev/null || true
  wait "${FACET_PID:-}" 2>/dev/null || true
}
trap cleanup EXIT

export FACET_BATCH_REPRO=1
export FACET_BATCH_REPRO_PORT="$PORT"
export FACET_BATCH_REPRO_DIR="$DEST"
export FACET_BATCH_REPRO_MODE="$MODE"
if [[ "$MODE" == "cancel" ]]; then
  export FACET_BATCH_REPRO_CANCEL=1
else
  unset FACET_BATCH_REPRO_CANCEL || true
fi

python3 "$SCRIPT_DIR/batch-repro/server.py" --port "$PORT" >"$LOG.server" 2>&1 &
SERVER_PID=$!
sleep 0.3

echo "Repro: mode=$MODE port=$PORT dest=$DEST" | tee "$LOG"
"$FACET_APP/Contents/MacOS/Facet" >"$LOG.app" 2>"$ERR" &
FACET_PID=$!

deadline=$((SECONDS + ${FACET_BATCH_REPRO_TIMEOUT:-30}))
while (( SECONDS < deadline )); do
  if ! kill -0 "$FACET_PID" 2>/dev/null; then
    echo "RESULTAT: processus fermé" | tee -a "$LOG"
    tail -40 "$ERR" | tee -a "$LOG" || true
    exit 2
  fi
  case "$MODE" in
    twice)
      count=$(find "$DEST" -maxdepth 1 -type f -name 'photo-*.jpg' | wc -l | tr -d ' ')
      [[ "$count" -ge 6 ]] && break
      ;;
    cancel)
      if grep -q 'annulation' "$ERR" 2>/dev/null; then
        break
      fi
      ;;
    single)
      [[ -f "$DEST/photo-a.jpg" ]] && break
      ;;
    csv)
      [[ -f "$DEST/export.csv" ]] && break
      ;;
    *)
      if [[ -f "$DEST/photo-a.jpg" && -f "$DEST/photo-b.jpg" && -f "$DEST/photo-c.jpg" ]]; then
        break
      fi
      ;;
  esac
  sleep 0.4
done

if ! kill -0 "$FACET_PID" 2>/dev/null; then
  echo "RESULTAT: processus fermé" | tee -a "$LOG"
  exit 2
fi

echo "RESULTAT: scénario $MODE atteint" | tee -a "$LOG"
tail -20 "$ERR" | tee -a "$LOG" || true
exit 0
