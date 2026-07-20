#!/usr/bin/env bash
# MineCluster - Server Manager
# Main orchestrator for the cluster
#
# Usage: server-manager.sh <command>
#   start-all      - Start all enabled servers
#   stop-all       - Stop all servers gracefully
#   start <id>     - Start a specific server
#   stop <id>      - Stop a specific server
#   restart <id>   - Restart a specific server
#   status         - Show status of all servers
#   failover       - Run failover check manually
#   sync           - Trigger world sync
#   promote <id>   - Promote a backup to primary
#   demote <id>    - Demote a primary to backup
#   logs <id>      - Tail logs for a server
#   console <id>   - Attach to server console
#   discover       - Scan for LAN nodes
#   nodes          - Show discovered cluster nodes
#   import-nodes   - Import discovered servers to config

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"
source "${BASE_DIR}/config/servers.conf"

mkdir -p "$PID_DIR" "$LOGS_DIR"

log() {
    local level="$1"; shift
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [${level^^}] $*"
}

get_server_config() {
    local server_id="$1" field="$2"
    local var_name="SERVER_${server_id}_${field}"
    echo "${!var_name:-}"
}

get_all_server_ids() {
    compgen -v | grep -oP '^SERVER_\K[a-z0-9]+(?=_NAME)' | sort -u
}

get_servers_by_role() {
    local role="$1"
    for sid in $(get_all_server_ids); do
        if [ "$(get_server_config "$sid" "ROLE")" == "$role" ] && \
           [ "$(get_server_config "$sid" "ENABLED")" == "true" ]; then
            echo "$sid"
        fi
    done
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

start_server() {
    local server_id="$1"

    if is_server_running "$server_id"; then
        log warn "Server $server_id is already running"
        return 0
    fi

    local server_type
    server_type=$(get_server_config "$server_id" "TYPE")
    local server_dir
    server_dir=$(get_server_config "$server_id" "DIR")
    local port
    port=$(get_server_config "$server_id" "PORT")
    local host
    host=$(get_server_config "$server_id" "HOST")

    local full_dir="${SERVERS_DIR}/${server_dir}"
    local log_file="${LOGS_DIR}/${server_id}.log"

    log info "Starting server: $server_id (${server_type}) on ${host}:${port}"

    case "$server_type" in
        bedrock)
            if [ ! -f "${full_dir}/bedrock_server" ]; then
                log error "Bedrock server binary not found at ${full_dir}/bedrock_server"
                return 1
            fi
            cd "$full_dir"
            nohup ./bedrock_server > "$log_file" 2>&1 &
            echo $! > "${PID_DIR}/${server_id}.pid"
            ;;
        java)
            if [ ! -f "${full_dir}/paper.jar" ]; then
                log error "Paper jar not found at ${full_dir}/paper.jar"
                return 1
            fi
            cd "$full_dir"
            nohup java -Xms"${JAVA_MIN_MEM}" -Xmx"${JAVA_MAX_MEM}" \
                -jar paper.jar --nogui \
                > "$log_file" 2>&1 &
            echo $! > "${PID_DIR}/${server_id}.pid"
            ;;
        *)
            log error "Unknown server type: $server_type"
            return 1
            ;;
    esac

    local pid
    pid=$(cat "${PID_DIR}/${server_id}.pid")
    log info "Server $server_id started with PID $pid"
}

stop_server() {
    local server_id="$1"
    local pid_file="${PID_DIR}/${server_id}.pid"

    if ! is_server_running "$server_id"; then
        log warn "Server $server_id is not running"
        return 0
    fi

    local pid
    pid=$(cat "$pid_file")
    log info "Stopping server $server_id (PID: $pid)..."

    kill -SIGTERM "$pid" 2>/dev/null || true

    local timeout=30
    while [ $timeout -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        timeout=$((timeout - 1))
    done

    if kill -0 "$pid" 2>/dev/null; then
        log warn "Force killing server $server_id..."
        kill -9 "$pid" 2>/dev/null || true
    fi

    rm -f "$pid_file"
    log info "Server $server_id stopped."
}

status_server() {
    local server_id="$1"
    local name
    name=$(get_server_config "$server_id" "NAME")
    local role
    role=$(get_server_config "$server_id" "ROLE")
    local type
    type=$(get_server_config "$server_id" "TYPE")
    local port
    port=$(get_server_config "$server_id" "PORT")
    local world
    world=$(get_server_config "$server_id" "WORLD")

    local status_str
    if is_server_running "$server_id"; then
        status_str="\033[0;32mRUNNING\033[0m"
    else
        status_str="\033[0;31mSTOPPED\033[0m"
    fi

    printf "  %-15s %-30s %-8s %-8s %-6s %-10s %b\n" \
        "$server_id" "$name" "$role" "$type" "$port" "$world" "$status_str"
}

promote_server() {
    local server_id="$1"

    log info "Promoting $server_id from backup to primary..."

    sed -i "s/^SERVER_${server_id}_ROLE=.*/SERVER_${server_id}_ROLE=\"primary\"/" \
        "${BASE_DIR}/config/servers.conf"

    log info "Server $server_id is now PRIMARY"
}

demote_server() {
    local server_id="$1"

    log info "Demoting $server_id from primary to backup..."

    sed -i "s/^SERVER_${server_id}_ROLE=.*/SERVER_${server_id}_ROLE=\"backup\"/" \
        "${BASE_DIR}/config/servers.conf"

    log info "Server $server_id is now BACKUP"
}

# --- Main ---

usage() {
    echo "MineCluster Server Manager"
    echo ""
    echo "Usage: $(basename "$0") <command> [args]"
    echo ""
    echo "Commands:"
    echo "  start-all              Start all enabled servers"
    echo "  stop-all               Stop all servers gracefully"
    echo "  start <server-id>      Start a specific server"
    echo "  stop <server-id>       Stop a specific server"
    echo "  restart <server-id>    Restart a specific server"
    echo "  status                 Show status of all servers"
    echo "  failover               Run failover check manually"
    echo "  sync                   Trigger world sync now"
    echo "  promote <server-id>    Promote backup to primary"
    echo "  demote <server-id>     Demote primary to backup"
    echo "  logs <server-id>       Tail server logs"
    echo "  console <server-id>    Attach to server console (screen)"
    echo "  discover               Scan LAN for other cluster nodes"
    echo "  nodes                  Show discovered cluster nodes"
    echo "  import-nodes           Import discovered servers to config"
    echo "  list                   List all server IDs"
    echo ""
    echo "Server IDs:"
    for sid in $(get_all_server_ids); do
        echo "  $sid"
    done
}

case "${1:-help}" in
    start-all)
        for sid in $(get_all_server_ids); do
            if [ "$(get_server_config "$sid" "ENABLED")" == "true" ]; then
                start_server "$sid" || log warn "Failed to start $sid, continuing..."
            fi
        done
        ;;
    stop-all)
        for sid in $(get_all_server_ids); do
            stop_server "$sid" 2>/dev/null || true
        done
        ;;
    start)
        [ -z "${2:-}" ] && { echo "Usage: $0 start <server-id>"; exit 1; }
        start_server "$2"
        ;;
    stop)
        [ -z "${2:-}" ] && { echo "Usage: $0 stop <server-id>"; exit 1; }
        stop_server "$2"
        ;;
    restart)
        [ -z "${2:-}" ] && { echo "Usage: $0 restart <server-id>"; exit 1; }
        stop_server "$2" 2>/dev/null || true
        sleep 2
        start_server "$2"
        ;;
    status)
        echo ""
        echo "MineCluster Status - $(date)"
        echo "========================================"
        printf "  %-15s %-30s %-8s %-8s %-6s %-10s %-8s\n" \
            "ID" "NAME" "ROLE" "TYPE" "PORT" "WORLD" "STATUS"
        echo "  ─────────────────────────────────────────────────────────────────────────────────"
        for sid in $(get_all_server_ids); do
            status_server "$sid"
        done

        # Show discovered nodes if discovery is enabled
        local discovery_enabled
        discovery_enabled=$(grep -oP '^DISCOVERY_ENABLED=\K.*' "${BASE_DIR}/config/cluster.conf" 2>/dev/null || echo "false")
        if [ "$discovery_enabled" == "true" ] && [ -f "${BASE_DIR}/state/discovered-nodes.json" ]; then
            local own_ip
            own_ip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1)
            local now
            now=$(date +%s)
            echo ""
            echo "  Discovered LAN Nodes:"
            echo "  ─────────────────────────────────────────────────────────────────────────────"
            jq -r --argjson now "$now" --arg own "$own_ip" \
                '.nodes | to_entries[] |
                select((.value.last_seen + 20) > $now) |
                select(.value.ip != $own) |
                "  \(.key)  \(.value.ip)  servers:\(.value.servers | length)  \(.value.cluster_name)"' \
                "${BASE_DIR}/state/discovered-nodes.json" 2>/dev/null || echo "  (none)"
        fi
        echo ""
        ;;
    failover)
        "${SCRIPT_DIR}/failover.sh"
        ;;
    sync)
        "${SCRIPT_DIR}/sync-worlds.sh"
        ;;
    promote)
        [ -z "${2:-}" ] && { echo "Usage: $0 promote <server-id>"; exit 1; }
        promote_server "$2"
        ;;
    demote)
        [ -z "${2:-}" ] && { echo "Usage: $0 demote <server-id>"; exit 1; }
        demote_server "$2"
        ;;
    logs)
        [ -z "${2:-}" ] && { echo "Usage: $0 logs <server-id>"; exit 1; }
        tail -f "${LOGS_DIR}/${2}.log"
        ;;
    console)
        [ -z "${2:-}" ] && { echo "Usage: $0 console <server-id>"; exit 1; }
        local_dir=$(get_server_config "$2" "DIR")
        screen -r "mc-${2}" 2>/dev/null || {
            log warn "No screen session for $2. Starting in screen..."
            screen -dmS "mc-${2}" bash -c "cd ${SERVERS_DIR}/${local_dir} && bash"
            screen -r "mc-${2}"
        }
        ;;
    list)
        for sid in $(get_all_server_ids); do
            echo "$sid"
        done
        ;;
    discover)
        "${SCRIPT_DIR}/discovery.sh" scan
        ;;
    nodes)
        "${SCRIPT_DIR}/discovery.sh" status
        ;;
    import-nodes)
        "${SCRIPT_DIR}/discovery.sh" export
        ;;
    help|*)
        usage
        ;;
esac
