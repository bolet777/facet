#!/usr/bin/env bash
# Facet viewer launcher: start | reuse | stop (macOS).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=facet-env.sh
. "$SCRIPT_DIR/facet-env.sh"
# shellcheck source=facet-process.sh
. "$SCRIPT_DIR/facet-process.sh"

MODE="${1:-run}"
FACET_URL="http://${FACET_HOST}:${FACET_PORT}"
LOG_OUT="$FACET_LOG_DIR/viewer.out.log"
LOG_ERR="$FACET_LOG_DIR/viewer.err.log"
FACET_READY_MAX_SEC="${FACET_READY_MAX_SEC:-90}"

_facet_notify() {
  local title="$1" message="$2"
  if [[ -n "${FACET_LAUNCHER_QUIET:-}" ]]; then
    echo "${title}: ${message}" >&2
    return
  fi
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display alert \"${title}\" message \"${message}\" as warning" 2>/dev/null || true
  else
    echo "${title}: ${message}" >&2
  fi
}

_facet_volume_ok() {
  [[ -z "$FACET_VOLUME_CHECK" ]] && return 0
  [[ -d "$FACET_VOLUME_CHECK" ]]
}

_facet_wait_ready() {
  local i
  for ((i = 1; i <= FACET_READY_MAX_SEC; i++)); do
    if _facet_health_ok; then
      return 0
    fi
    sleep 1
  done
  return 1
}

_facet_uses_browser_ui() {
  [[ "${FACET_UI:-browser}" == "browser" ]]
}

_facet_open_browser() {
  if ! _facet_uses_browser_ui; then
    _facet_log "open browser skipped (FACET_UI=${FACET_UI:-browser})"
    return 0
  fi
  if [[ -n "${FACET_LAUNCHER_NO_OPEN:-}" ]]; then
    _facet_log "open browser skipped (FACET_LAUNCHER_NO_OPEN)"
    return 0
  fi
  local now
  now="$(date +%s)"
  if [[ -n "${_FACET_LAST_BROWSER_OPEN:-}" ]] && (( now - _FACET_LAST_BROWSER_OPEN < 3 )); then
    _facet_log "open browser skipped (debounce)"
    return 0
  fi
  _FACET_LAST_BROWSER_OPEN=$now
  local target="$FACET_URL"
  local key_file
  key_file="$(_facet_access_key_file)"
  if [[ -f "$key_file" ]]; then
    local key
    key="$(tr -d '\r\n' <"$key_file")"
    if [[ -n "$key" ]]; then
      # One-shot exchange. The URL is not written to launcher.log.
      target="http://${FACET_HOST}:${FACET_PORT}/api/access?access_key=${key}"
      _facet_log "open browser via access gate"
    else
      _facet_log "open browser"
    fi
  else
    _facet_log "open browser"
  fi
  command -v open >/dev/null 2>&1 && open "$target"
}

_facet_prereq() {
  if ! _facet_volume_ok; then
    _facet_notify "Facet" "Volume non monté : $FACET_VOLUME_CHECK"
    exit 1
  fi
  if [[ ! -f "$DB_PATH" ]]; then
    _facet_notify "Facet" "Base introuvable : $DB_PATH"
    exit 1
  fi
  if [[ ! -x "$FACET_PYTHON" ]]; then
    _facet_notify "Facet" "Python introuvable : $FACET_PYTHON"
    exit 1
  fi
  if [[ ! -f "$FACET_CONFIG" ]]; then
    _facet_notify "Facet" "Config introuvable : $FACET_CONFIG"
    exit 1
  fi
  mkdir -p "$FACET_LOG_DIR"
}

_facet_attach_and_wait() {
  local pid
  pid="$(_facet_resolve_managed_pid)"
  if [[ -z "$pid" ]]; then
    _facet_log "attach: no managed pid"
    return 1
  fi
  _facet_log "attach: wait pid=$pid"
  local on_signal
  on_signal() {
    _facet_log "attach: signal, stopping"
    _facet_stop_managed || _facet_stop_pid "$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    _facet_clear_launch_state
    exit 0
  }
  trap on_signal INT TERM
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
  done
  _facet_clear_launch_state
  _facet_log "attach: server exited"
  exit 0
}

_facet_reuse_ui() {
  if [[ "${FACET_APP_BUNDLE:-}" == 1 ]] && command -v osascript >/dev/null 2>&1; then
    local choice msg
    if _facet_uses_browser_ui; then
      msg="Ouvrir la galerie dans le navigateur, ou arrêter ce serveur Facet ?"
    else
      msg="Afficher la fenêtre Facet, ou arrêter ce serveur ?"
    fi
    choice="$(osascript -e "button returned of (display alert \"Facet est déjà actif\" message \"${msg}\" buttons {\"Ouvrir\", \"Quitter Facet\"} default button \"Ouvrir\" cancel button \"Quitter Facet\")" 2>/dev/null || echo "Ouvrir")"
    if [[ "$choice" == "Quitter Facet" ]]; then
      if _facet_stop_managed; then
        _facet_notify "Facet" "Serveur arrêté."
      else
        _facet_notify "Facet" "Impossible d'arrêter le serveur."
        exit 1
      fi
      exit 0
    fi
  fi
  if ! _facet_uses_browser_ui && [[ "${FACET_APP_BUNDLE:-}" == 1 ]]; then
    _facet_log "reuse: webview attach"
    _facet_attach_and_wait
  fi
  _facet_log "reuse: open UI"
  _facet_open_browser
  exit 0
}

_facet_prepare_start() {
  local journal
  if journal="$(_facet_update_journal)"; then
    # The update command verifies a held switch before it drops the journal.
    # That probe may start only when HEAD and the client already match the new side.
    local allow=0
    if [[ "${FACET_ORCH_PUBLISHING:-}" == 1 ]] \
      && bash "$SCRIPT_DIR/switch-update.sh" --code "$FACET_CODE" --root "$FACET_INSTALL_ROOT" --check-consistent >/dev/null 2>&1; then
      allow=1
    fi
    if [[ "$allow" -eq 0 ]]; then
      _facet_log "start refused: unfinished update ($journal)"
      _facet_notify "Facet" "Une mise à jour est interrompue : le code et le client peuvent ne pas correspondre. Terminez-la ou annulez-la avec switch-update.sh --resume ou --rollback (voir UPDATING.md)."
      exit 1
    fi
    _facet_log "start allowed: held update is consistent ($journal)"
  fi
  if ! _facet_acquire_start_lock; then
    _facet_notify "Facet" "Un autre lancement est en cours. Réessayez dans un instant."
    exit 1
  fi
  _facet_reconcile_launch_state
  if _facet_serving; then
    if [[ ! -f "$(_facet_launch_file)" ]]; then
      _facet_adopt_listener || true
    fi
    _facet_reuse_ui
  fi
  if _facet_port_blocked_by_other; then
    _facet_notify "Facet" "Port $FACET_PORT déjà utilisé (pas par Facet)."
    exit 1
  fi
}

_facet_viewer_key() {
  _facet_ensure_access_key || return 1
  local key
  key="$(tr -d '\r\n' <"$(_facet_access_key_file)")"
  [[ -n "$key" ]] || return 1
  printf '%s' "$key"
}

_facet_start_background() {
  _facet_prepare_start
  local key
  key="$(_facet_viewer_key)" || {
    _facet_notify "Facet" "Impossible de préparer la clé d'accès locale."
    exit 1
  }
  cd "$FACET_CODE"
  export DB_PATH FACET_CONFIG
  _facet_log "start background port=$FACET_PORT"
  # Prefix, not a logged assignment: the key reaches the viewer only.
  FACET_ACCESS_KEY="$key" nohup "$FACET_PYTHON" viewer.py --production --host "$FACET_HOST" --port "$FACET_PORT" \
    >>"$LOG_OUT" 2>>"$LOG_ERR" &
  local pid=$!
  _facet_write_launch_state "$pid"
  if ! _facet_wait_ready; then
    _facet_notify "Facet" "Pas de réponse après ${FACET_READY_MAX_SEC} s. Voir $LOG_ERR"
    _facet_stop_pid "$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
    _facet_clear_launch_state
    exit 1
  fi
  _facet_open_browser
  _facet_log "ready pid=$pid"
}

_facet_start_foreground_app() {
  _facet_prepare_start
  local key
  key="$(_facet_viewer_key)" || {
    _facet_notify "Facet" "Impossible de préparer la clé d'accès locale."
    exit 1
  }
  cd "$FACET_CODE"
  export DB_PATH FACET_CONFIG
  local vpid=0 waiter=0

  _facet_log "start app foreground port=$FACET_PORT"

  _facet_on_app_signal() {
    _facet_log "app signal: stopping managed viewer"
    if [[ "$vpid" -gt 0 ]] && _facet_pid_alive "$vpid"; then
      _facet_stop_managed || _facet_stop_pid "$vpid" || kill -TERM "$vpid" 2>/dev/null || true
    else
      _facet_stop_managed || true
    fi
    _facet_clear_launch_state
    exit 0
  }
  trap _facet_on_app_signal INT TERM

  FACET_ACCESS_KEY="$key" "$FACET_PYTHON" viewer.py --production --host "$FACET_HOST" --port "$FACET_PORT" &
  vpid=$!
  _facet_write_launch_state "$vpid"

  if _facet_wait_ready; then
    if [[ "${FACET_APP_OPEN_ON_START:-1}" == 1 ]] && _facet_uses_browser_ui; then
      _facet_open_browser
    else
      _facet_log "ready: webview (no browser)"
    fi
  else
    _facet_notify "Facet" "Le serveur ne répond pas. Logs : $FACET_LOG_DIR"
  fi

  if ! wait "$vpid"; then
    _facet_log "viewer exited with error"
  fi
  _facet_clear_launch_state
  _facet_log "app session ended"
}

_facet_cmd_status() {
  _facet_reconcile_launch_state
  if _facet_state_registered; then
    echo "Facet: actif (pid=$(_facet_read_launch_field pid), $FACET_URL)"
    echo "Logs: $FACET_LOG_DIR"
    exit 0
  fi
  if _facet_serving; then
    local pid
    pid="$(_facet_resolve_managed_pid)"
    echo "Facet: actif (pid=${pid:-?}, session non enregistrée, $FACET_URL)"
    echo "Logs: $FACET_LOG_DIR"
    exit 0
  fi
  if _facet_port_blocked_by_other; then
    echo "Facet: port $FACET_PORT occupé par un autre service."
    exit 2
  fi
  echo "Facet: inactif."
  exit 1
}

_facet_cmd_stop() {
  if _facet_serving; then
    if _facet_stop_managed; then
      echo "Facet arrêté."
      [[ -z "${FACET_LAUNCHER_QUIET:-}" ]] && _facet_notify "Facet" "Serveur arrêté."
      exit 0
    fi
    _facet_notify "Facet" "Arrêt refusé : le processus ne correspond pas à cette bibliothèque."
    exit 1
  fi
  if _facet_port_blocked_by_other; then
    _facet_notify "Facet" "Le port $FACET_PORT est utilisé par un autre programme — arrêt refusé."
    exit 1
  fi
  [[ -z "${FACET_LAUNCHER_QUIET:-}" ]] && _facet_notify "Facet" "Aucun serveur Facet géré à arrêter."
  exit 0
}

_facet_prereq
if [[ "$MODE" != "status" ]]; then
  _facet_reconcile_launch_state
fi

case "$MODE" in
  run)
    _facet_start_background
    ;;
  app)
    _facet_start_foreground_app
    ;;
  open)
    if _facet_serving; then
      if _facet_uses_browser_ui; then
        _facet_open_browser
        _facet_log "open: browser"
      else
        _facet_log "open: webview (no browser)"
      fi
      exit 0
    fi
    _facet_notify "Facet" "Aucune instance Facet sur $FACET_URL"
    exit 1
    ;;
  stop|quit)
    _facet_cmd_stop
    ;;
  status)
    _facet_cmd_status
    ;;
  url)
    echo "$FACET_URL"
    ;;
  access-key-path)
    _facet_ensure_access_key || exit 1
    printf '%s\n' "$(_facet_access_key_file)"
    ;;
  ui)
    echo "${FACET_UI:-browser}"
    ;;
  -h|--help)
    cat <<EOF
Usage: launch-facet.sh [run|app|open|stop|status|url|ui|access-key-path]

  run / app — sérialisés par facet-start.lock.d (mkdir)
  status / open — lecture seule (pas d'adoption automatique)
  stop — arrêt d'un viewer conforme (fichier ou détecté, sans adoption)

FACET_READY_MAX_SEC, FACET_START_LOCK_WAIT dans install.env
EOF
    exit 0
    ;;
  *)
    echo "Mode inconnu: $MODE" >&2
    exit 1
    ;;
esac