#!/usr/bin/env bash
# Repro contrôlée lot WKWebView — sans bibliothèque Facet.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PORT="${FACET_BATCH_REPRO_PORT:-18765}"
DEST="${FACET_BATCH_REPRO_DIR:-$(mktemp -d /tmp/facet-batch-repro.XXXXXX)}"
FACET_APP="${FACET_APP:-$HOME/Applications/Facet.app}"
LOG="/tmp/facet-batch-repro-$$.log"
ERR="/tmp/facet-batch-repro-$$.stderr"

cleanup() {
  [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null || true
  [[ -n "${FACET_PID:-}" ]] && kill "$FACET_PID" 2>/dev/null || true
}
trap cleanup EXIT

export FACET_BATCH_REPRO=1
export FACET_BATCH_REPRO_PORT="$PORT"
export FACET_BATCH_REPRO_DIR="$DEST"
export FACET_BATCH_PROGRESS="${FACET_BATCH_PROGRESS:-windowTitle}"
export FACET_DIAG_BATCH=1

python3 "$SCRIPT_DIR/batch-repro/server.py" --port "$PORT" &
SERVER_PID=$!
sleep 0.3

pkill -x Facet 2>/dev/null || true
sleep 0.5

echo "Repro: port=$PORT dest=$DEST progress=$FACET_BATCH_PROGRESS" | tee "$LOG"
log stream --predicate 'subsystem == "ca.bolet777.facet.viewer" AND category == "BatchDownload"' --style compact >"$LOG.stream" 2>&1 &
STREAM_PID=$!

"$FACET_APP/Contents/MacOS/Facet" 2>"$ERR" &
FACET_PID=$!

deadline=$((SECONDS + 45))
alive=1
while (( SECONDS < deadline )); do
  if ! kill -0 "$FACET_PID" 2>/dev/null; then
    alive=0
    break
  fi
  if [[ -f "$DEST/photo-a.jpg" && -f "$DEST/photo-b.jpg" && -f "$DEST/photo-c.jpg" ]]; then
  break
  fi
  sleep 0.5
done

kill "$STREAM_PID" 2>/dev/null || true

echo "--- stderr (diag) ---" | tee -a "$LOG"
tail -50 "$ERR" | tee -a "$LOG"
echo "--- jalons ---" | tee -a "$LOG"
tail -30 "$LOG.stream" | tee -a "$LOG"
echo "--- fichiers $DEST ---" | tee -a "$LOG"
ls -la "$DEST" | tee -a "$LOG"

if (( alive == 0 )); then
  echo "RESULTAT: PROCESSUS FERMÉ (crash ou quit)" | tee -a "$LOG"
  exit 2
fi

count=$(find "$DEST" -maxdepth 1 -type f -name 'photo-*.jpg' 2>/dev/null | wc -l | tr -d ' ')
if [[ "$count" == "3" ]]; then
  echo "RESULTAT: 3 fichiers OK" | tee -a "$LOG"
  kill "$FACET_PID" 2>/dev/null || true
  exit 0
fi

echo "RESULTAT: incomplet ($count/3 fichiers)" | tee -a "$LOG"
kill "$FACET_PID" 2>/dev/null || true
exit 1