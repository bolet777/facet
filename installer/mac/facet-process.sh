# shellcheck shell=bash
# Process identity and launch-state helpers for Facet macOS. Dot-source only.

_facet_launch_file() {
  echo "${FACET_INSTALL_ROOT}/data/facet-viewer.launch"
}

_facet_start_lock_dir() {
  echo "${FACET_INSTALL_ROOT}/data/facet-start.lock.d"
}

# switch-update.sh keeps a journal in <.git>/facet-update from the moment it stops the
# viewer until the code and client are both on one version again. While it exists the
# checkout can hold the new code with the old client (or the reverse): never start it.
_facet_update_journal() {
  local gitdir
  gitdir="$(git -C "$FACET_CODE" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  [[ -f "$gitdir/facet-update/journal" ]] || return 1
  printf '%s' "$gitdir/facet-update/journal"
}

_facet_launch_log() {
  echo "${FACET_LOG_DIR}/launcher.log"
}

_facet_log() {
  local msg="$1"
  mkdir -p "$FACET_LOG_DIR"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$msg" >>"$(_facet_launch_log)"
}

_facet_read_launch_field() {
  local key="$1"
  local file val
  file="$(_facet_launch_file)"
  [[ -f "$file" ]] || return 0
  val="$(awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$file")"
  [[ -n "$val" ]] && printf '%s' "$val"
  return 0
}

_facet_write_launch_state() {
  local pid="$1"
  local file
  file="$(_facet_launch_file)"
  mkdir -p "$(dirname "$file")"
  cat >"$file" <<EOF
pid=$pid
port=$FACET_PORT
host=$FACET_HOST
db_path=$DB_PATH
config_path=$FACET_CONFIG
python_path=$FACET_PYTHON
facet_code=$FACET_CODE
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
  _facet_log "record pid=$pid port=$FACET_PORT db=$DB_PATH"
}

_facet_clear_launch_state() {
  rm -f "$(_facet_launch_file)"
  _facet_log "cleared launch state"
}

_facet_pid_alive() {
  local pid="$1"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

_facet_cmdline_matches() {
  local pid="$1"
  local args
  args="$(ps -p "$pid" -o args= 2>/dev/null)" || return 1
  [[ "$args" == *viewer.py* ]] || return 1
  [[ "$args" == *"--port $FACET_PORT"* ]] || return 1
  [[ "$args" == *"--host $FACET_HOST"* ]] || return 1
  local cwd
  cwd="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
  [[ -n "$cwd" && "$cwd" == "$FACET_CODE" ]] || return 1
  return 0
}

_facet_environ_matches() {
  local pid="$1"
  local envline
  envline="$(ps eww -p "$pid" 2>/dev/null)" || return 1
  [[ "$envline" == *"DB_PATH=$DB_PATH"* ]] || return 1
  [[ "$envline" == *"FACET_CONFIG=$FACET_CONFIG"* ]] || return 1
  return 0
}

_facet_verify_managed_pid() {
  local pid="$1"
  local recorded
  recorded="$(_facet_read_launch_field pid)"
  if [[ -n "$recorded" && "$recorded" != "$pid" ]]; then
    return 1
  fi
  _facet_pid_alive "$pid" || return 1
  _facet_cmdline_matches "$pid" || return 1
  _facet_environ_matches "$pid" || return 1
  return 0
}

_facet_find_managed_listener_pid() {
  local pid
  for pid in $(lsof -nP -iTCP:"$FACET_PORT" -sTCP:LISTEN -t 2>/dev/null); do
    if _facet_cmdline_matches "$pid" && _facet_environ_matches "$pid"; then
      echo "$pid"
      return 0
    fi
  done
  return 1
}

# Per-library key for the viewer's FACET_ACCESS_KEY gate. Not the official macOS
# app's ~/Library key, and never written to launcher.log or the launch file.
_facet_access_key_file() {
  printf '%s' "${FACET_INSTALL_ROOT}/data/access.key"
}

_facet_ensure_access_key() {
  local file dir tmp py
  file="$(_facet_access_key_file)"
  if [[ -f "$file" ]]; then
    chmod 600 "$file" 2>/dev/null || true
    return 0
  fi
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  tmp="${file}.tmp.$$"
  py="${FACET_PYTHON:-}"
  if [[ ! -x "$py" ]]; then
    py="$(command -v python3 || true)"
  fi
  [[ -n "$py" && -x "$py" ]] || return 1
  FACET_ACCESS_KEY_PATH="$tmp" "$py" -c 'import os, secrets
p = os.environ["FACET_ACCESS_KEY_PATH"]
fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, secrets.token_urlsafe(32).encode())
os.close(fd)
'
  if [[ -f "$file" ]]; then
    rm -f "$tmp"
  else
    mv "$tmp" "$file"
  fi
  chmod 600 "$file"
}

_facet_health_ok() {
  local url="http://${FACET_HOST}:${FACET_PORT}/health"
  local file key
  file="$(_facet_access_key_file)"
  if [[ -f "$file" ]]; then
    key="$(tr -d '\r\n' <"$file")"
    [[ -n "$key" ]] || return 1
    curl -sf --connect-timeout 2 --max-time 4 -H "X-Facet-Access-Key: ${key}" "$url" >/dev/null 2>&1
    return
  fi
  curl -sf --connect-timeout 2 --max-time 4 "$url" >/dev/null 2>&1
}

_facet_port_listening() {
  lsof -nP -iTCP:"$FACET_PORT" -sTCP:LISTEN >/dev/null 2>&1
}

_facet_reconcile_launch_state() {
  local pid
  pid="$(_facet_read_launch_field pid)"
  if [[ -z "$pid" ]]; then
    return 0
  fi
  if _facet_verify_managed_pid "$pid"; then
    return 0
  fi
  _facet_log "stale launch state (pid=$pid)"
  _facet_clear_launch_state
}

# Read-only: conforming viewer reachable (launch file OR listener), no side effects.
_facet_serving() {
  _facet_reconcile_launch_state
  local pid
  pid="$(_facet_read_launch_field pid)"
  if [[ -n "$pid" ]] && _facet_verify_managed_pid "$pid" && _facet_health_ok; then
    return 0
  fi
  pid="$( (_facet_find_managed_listener_pid) 2>/dev/null || true)"
  [[ -n "$pid" ]] && _facet_health_ok
}

# Registered session only (launch file), read-only aside from reconcile stale file.
_facet_state_registered() {
  _facet_reconcile_launch_state
  local pid
  pid="$(_facet_read_launch_field pid)"
  [[ -n "$pid" ]] && _facet_verify_managed_pid "$pid" && _facet_health_ok
}

_facet_adopt_listener() {
  local pid
  pid="$( (_facet_find_managed_listener_pid) 2>/dev/null || true)"
  if [[ -z "$pid" ]]; then
    return 1
  fi
  _facet_write_launch_state "$pid"
  _facet_log "adopted listener pid=$pid"
  return 0
}

_facet_resolve_managed_pid() {
  local pid
  pid="$(_facet_read_launch_field pid)"
  if [[ -n "$pid" ]] && _facet_verify_managed_pid "$pid"; then
    printf '%s' "$pid"
    return 0
  fi
  pid="$( (_facet_find_managed_listener_pid) 2>/dev/null || true)"
  [[ -n "$pid" ]] && printf '%s' "$pid"
}

_facet_port_blocked_by_other() {
  _facet_port_listening || return 1
  _facet_serving && return 1
  return 0
}

FACET_START_LOCK_HELD=""

_facet_release_start_lock() {
  local lockdir
  lockdir="${FACET_START_LOCK_HELD:-}"
  [[ -n "$lockdir" && -d "$lockdir" ]] || return 0
  rm -rf "$lockdir" 2>/dev/null || true
  FACET_START_LOCK_HELD=""
  _facet_log "start lock released"
}

_facet_acquire_start_lock() {
  local lockdir wait="${FACET_START_LOCK_WAIT:-120}" i stale
  lockdir="$(_facet_start_lock_dir)"
  for ((i = 0; i < wait; i++)); do
    if mkdir "$lockdir" 2>/dev/null; then
      FACET_START_LOCK_HELD="$lockdir"
      printf '%s\n' "$$" >"$lockdir/owner.pid"
      trap _facet_release_start_lock EXIT
      _facet_log "start lock acquired (pid=$$)"
      return 0
    fi
    if [[ -f "$lockdir/owner.pid" ]]; then
      stale="$(tr -d '[:space:]' <"$lockdir/owner.pid")"
      if [[ -n "$stale" ]] && ! kill -0 "$stale" 2>/dev/null; then
        _facet_log "start lock: stale owner pid=$stale"
        rm -rf "$lockdir" 2>/dev/null || true
        continue
      fi
    elif [[ -d "$lockdir" ]]; then
      _facet_log "start lock: orphan directory (no owner.pid)"
      rm -rf "$lockdir" 2>/dev/null || true
      continue
    fi
    sleep 1
  done
  _facet_log "start lock timeout after ${wait}s"
  return 1
}

_facet_stop_pid() {
  local pid="$1"
  local i
  if ! _facet_cmdline_matches "$pid" || ! _facet_environ_matches "$pid"; then
    return 1
  fi
  _facet_log "stop TERM pid=$pid"
  kill -TERM "$pid" 2>/dev/null || return 1
  for ((i = 0; i < 30; i++)); do
    _facet_pid_alive "$pid" || break
    sleep 0.2
  done
  if _facet_pid_alive "$pid"; then
    _facet_log "stop KILL pid=$pid"
    kill -KILL "$pid" 2>/dev/null || true
    sleep 0.5
  fi
  ! _facet_pid_alive "$pid"
}

_facet_stop_managed() {
  _facet_reconcile_launch_state
  local pid
  pid="$(_facet_resolve_managed_pid)"
  if [[ -z "$pid" ]]; then
    _facet_log "stop: no managed process"
    _facet_clear_launch_state
    return 0
  fi
  if _facet_stop_pid "$pid"; then
    _facet_clear_launch_state
    return 0
  fi
  _facet_log "stop: pid $pid failed identity or shutdown"
  return 1
}