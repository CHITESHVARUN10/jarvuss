#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -d "$SCRIPT_DIR/../Resources/backend" ]]; then
  BACKEND_DIR="$(cd "$SCRIPT_DIR/../Resources/backend" && pwd)"
else
  BACKEND_DIR="$(cd "$SCRIPT_DIR/../backend" && pwd)"
fi
NATIVE_HELPER="$SCRIPT_DIR/JarvisBackend"
if [[ ! -x "$NATIVE_HELPER" ]]; then
  NATIVE_HELPER="$SCRIPT_DIR/../rust-core/target/release/jarvis-backend"
fi
PID_DIR="${JARVIS_DATA_DIR:-$HOME/Library/Application Support/Jarvis}"
case "$PID_DIR" in "~/"*) PID_DIR="$HOME/${PID_DIR:2}" ;; esac
PID_FILE="$PID_DIR/backend.pid"
LOG_DIR="$PID_DIR/logs"
LOG_FILE="$LOG_DIR/backend.log"
HOST="127.0.0.1"
PORT="${JARVIS_BACKEND_PORT:-8000}"

# Logs and the access token are for this user only.
umask 077
mkdir -p "$PID_DIR" "$LOG_DIR"

export JARVIS_DATA_DIR="$PID_DIR"

is_pid_running() {
  local pid="$1"
  if [[ -z "$pid" ]]; then
    return 1
  fi
  kill -0 "$pid" >/dev/null 2>&1 || return 1
  local backend_command
  backend_command="$(/bin/ps -p "$pid" -o command= 2>/dev/null)" || return 1
  [[ "$backend_command" == "$NATIVE_HELPER --backend-dir "* ]]
}

is_port_open() {
  nc -z "$HOST" "$PORT" >/dev/null 2>&1
}

if [[ -f "$PID_FILE" ]]; then
  existing_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if is_pid_running "$existing_pid"; then
    exit 0
  fi
  rm -f "$PID_FILE"
fi

if is_port_open; then
  exit 0
fi

if [[ ! -x "$NATIVE_HELPER" ]]; then
  print -u2 "JarvisBackend is missing. Build or reinstall the signed Jarvis app."
  exit 1
fi
nohup "$NATIVE_HELPER" --backend-dir "$BACKEND_DIR" >> "$LOG_FILE" 2>&1 &
echo $! > "$PID_FILE"
