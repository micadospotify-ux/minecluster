#!/usr/bin/env bash
# MineCluster - Stop Server
# Gracefully stops a server instance
#
# Usage: stop-server.sh <server-id> [--force]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"
source "${BASE_DIR}/config/servers.conf"

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [STOP] $*"
}

get_server_config() {
    local server_id="$1" field="$2"
    local var_name="SERVER_${server_id}_${field}"
    echo "${!var_name:-}"
}

is_server_running() {
    local server_id="$1"
    local pid_file="${PID_DIR}/${server_id}.pid"

    if [ -f "$pid_file" ]; then
        local pid
        pid=$(cat "$pid_file")
        if kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        rm -f "$pid_file"
    fi
    return 1
}

stop_bedrock() {
    local pid="$1"
    log "Stopping Bedrock server (PID: $pid)..."

    kill -SIGTERM "$pid" 2>/dev/null || true

    local timeout=30
    while [ $timeout -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        timeout=$((timeout - 1))
    done

    if kill -0 "$pid" 2>/dev/null; then
        log "Force killing Bedrock server..."
        kill -9 "$pid" 2>/dev/null || true
    fi

    log "Bedrock server stopped"
}

stop_java() {
    local pid="$1"
    log "Stopping Java server (PID: $pid)..."

    # Send "stop" command via RCON or console if possible
    local server_id
    server_id="${2:-}"

    if [ -n "$server_id" ]; then
        local server_dir_name
        server_dir_name=$(get_server_config "$server_id" "DIR")
        local full_dir="${SERVERS_DIR}/${server_dir_name}"

        # Try to send stop command via screen
        if command -v screen &>/dev/null; then
            screen -S "mc-${server_id}" -X stuff "stop\n" 2>/dev/null || true
        fi
    fi

    # Wait for graceful shutdown
    local timeout=60
    while [ $timeout -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        timeout=$((timeout - 1))
    done

    if kill -0 "$pid" 2>/dev/null; then
        log "Sending SIGTERM..."
        kill -SIGTERM "$pid" 2>/dev/null || true
        sleep 5
    fi

    if kill -0 "$pid" 2>/dev/null; then
        log "Force killing Java server..."
        kill -9 "$pid" 2>/dev/null || true
    fi

    log "Java server stopped"
}

# --- Main ---

SERVER_ID="${1:-}"
FORCE="${2:-}"

if [ -z "$SERVER_ID" ]; then
    echo "Usage: $(basename "$0") <server-id> [--force]"
    exit 1
fi

if [ -z "$(get_server_config "$SERVER_ID" "NAME")" ]; then
    log "ERROR: Unknown server ID: $SERVER_ID"
    exit 1
fi

if ! is_server_running "$SERVER_ID"; then
    log "Server $SERVER_ID is not running"
    # Clean up stale PID file
    rm -f "${PID_DIR}/${SERVER_ID}.pid"
    exit 0
fi

PID=$(cat "${PID_DIR}/${SERVER_ID}.pid")
SERVER_TYPE=$(get_server_config "$SERVER_ID" "TYPE")

case "$SERVER_TYPE" in
    bedrock)
        stop_bedrock "$PID"
        ;;
    java)
        stop_java "$PID" "$SERVER_ID"
        ;;
esac

# Clean up
rm -f "${PID_DIR}/${SERVER_ID}.pid"

# Kill screen session if exists
if command -v screen &>/dev/null; then
    screen -S "mc-${SERVER_ID}" -X quit 2>/dev/null || true
fi

log "Server $SERVER_ID stopped successfully"
