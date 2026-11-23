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
  for ((i = 1; i <= 90; i++)); do
    if _facet_health_ok; then
      return 0
    fi
    sleep 1
  done
  return 1
}

_facet_open_browser() {
  command -v open >/dev/null 2>&1 && open "$FACET_URL"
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

# Server already up: open UI. From Facet.app, offer Quitter.
_facet_reuse_ui() {
  if [[ "${FACET_APP_BUNDLE:-}" == 1 ]] && command -v osascript >/dev/null 2>&1; then
    local choice
    choice="$(osascript -e 'button returned of (display alert "Facet est déjà actif" message "Ouvrir la galerie dans le navigateur, ou arrêter ce serveur Facet ?" buttons {"Ouvrir", "Quitter Facet"} default button "Ouvrir" cancel button "Quitter Facet")' 2>/dev/null || echo "Ouvrir")"
    if [[ "$choice" == "Quitter Facet" ]]; then
      if _facet_stop_managed; then
        _facet_notify "Facet" "Serveur arrêté."
      else
        _facet_notify "Facet" "Impossible d'arrêter le serveur (identité non reconnue)."
        exit 1
      fi
      exit 0
    fi
  fi
  _facet_log "reuse: open UI"
  _facet_open_browser
  exit 0
}

_facet_start_background() {
  cd "$FACET_CODE"
  export DB_PATH FACET_CONFIG
  _facet_log "start background port=$FACET_PORT"
  nohup "$FACET_PYTHON" viewer.py --production --host "$FACET_HOST" --port "$FACET_PORT" \
    >>"$LOG_OUT" 2>>"$LOG_ERR" &
  local pid=$!
  _facet_write_launch_state "$pid"
  if ! _facet_wait_ready; then
    _facet_notify "Facet" "Pas de réponse après 90 s. Voir $LOG_ERR et $(_facet_launch_log)"
    _facet_stop_pid "$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
    _facet_clear_launch_state
    exit 1
  fi
  _facet_open_browser
  _facet_log "ready pid=$pid"
}

_facet_start_foreground_app() {
  cd "$FACET_CODE"
  export DB_PATH FACET_CONFIG
  local vpid waiter

  _facet_log "start app foreground port=$FACET_PORT"

  (
    if _facet_wait_ready; then
      _facet_open_browser
    else
      _facet_notify "Facet" "Le serveur ne répond pas. Logs : $FACET_LOG_DIR"
    fi
  ) &
  waiter=$!

  _facet_on_app_signal() {
    kill "$waiter" 2>/dev/null || true
    if [[ -n "${vpid:-}" ]] && _facet_pid_alive "$vpid"; then
      _facet_stop_managed || kill -TERM "$vpid" 2>/dev/null || true
    fi
    exit 0
  }
  trap _facet_on_app_signal INT TERM

  "$FACET_PYTHON" viewer.py --production --host "$FACET_HOST" --port "$FACET_PORT" &
  vpid=$!
  _facet_write_launch_state "$vpid"

  if ! wait "$vpid"; then
    _facet_log "viewer exited with error"
  fi
  kill "$waiter" 2>/dev/null || true
  _facet_clear_launch_state
  _facet_log "app session ended"
}

_facet_cmd_status() {
  if _facet_managed_running; then
    echo "Facet: actif (pid=$(_facet_read_launch_field pid), $FACET_URL)"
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
  if _facet_managed_running; then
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
_facet_reconcile_launch_state

case "$MODE" in
  run)
    if _facet_managed_running; then _facet_reuse_ui; fi
    if _facet_port_blocked_by_other; then
      _facet_notify "Facet" "Port $FACET_PORT déjà utilisé (pas par Facet)."
      exit 1
    fi
    _facet_start_background
    ;;
  app)
    if _facet_managed_running; then _facet_reuse_ui; fi
    if _facet_port_blocked_by_other; then
      _facet_notify "Facet" "Port $FACET_PORT déjà utilisé (pas par Facet)."
      exit 1
    fi
    _facet_start_foreground_app
    ;;
  open)
    if _facet_managed_running; then _facet_reuse_ui; fi
    _facet_notify "Facet" "Aucune instance Facet sur $FACET_URL"
    exit 1
    ;;
  stop|quit)
    _facet_cmd_stop
    ;;
  status)
    _facet_cmd_status
    ;;
  -h|--help)
    cat <<EOF
Usage: launch-facet.sh [run|app|open|stop|status]

  run   — démarre en arrière-plan (Facet.command), ouvre le navigateur
  app   — premier plan pour Facet.app (Cmd+Q arrête le serveur géré)
  open  — ouvre l'UI si une instance gérée tourne déjà
  stop  — arrête uniquement un viewer dont l'identité correspond (DB, config, port)
  status — état du serveur géré

Politique: une instance déjà active n'est pas redémarrée ; on ouvre l'UI.
  stop ne touche pas un autre service sur le même port.
Logs: \$FACET_INSTALL_ROOT/logs/ (viewer.*.log, launcher.log)
EOF
    exit 0
    ;;
  *)
    echo "Mode inconnu: $MODE" >&2
    exit 1
    ;;
esac