#!/usr/bin/env bash
# MineCluster - Health Check
# Monitors all servers and triggers failover when needed
#
# Usage: health-check.sh [--once] [--daemon]
#   --once    Run a single check cycle
#   --daemon  Run continuously (default)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"
source "${BASE_DIR}/config/servers.conf"

mkdir -p "${PID_DIR}" "${LOGS_DIR}"

STATE_DIR="${BASE_DIR}/state"
mkdir -p "$STATE_DIR"

log() {
    local level="$1"; shift
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [HEALTH] [${level^^}] $*"
}

get_server_config() {
    local server_id="$1" field="$2"
    local var_name="SERVER_${server_id}_${field}"
    echo "${!var_name:-}"
}

get_all_server_ids() {
    compgen -v | grep -oP '^SERVER_\K[a-z0-9]+(?=_NAME)' | sort -u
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

check_port() {
    local host="$1" port="$2" timeout="${3:-$HEALTH_CHECK_TIMEOUT}"

    if command -v nc &>/dev/null; then
        nc -z -w "$timeout" "$host" "$port" 2>/dev/null
    elif command -v timeout &>/dev/null; then
        timeout "$timeout" bash -c "echo >/dev/tcp/${host}/${port}" 2>/dev/null
    else
        (echo > /dev/tcp/"$host"/"$port") 2>/dev/null
    fi
}

check_bedrock() {
    local host="$1" port="$2"

    if command -v bedrock-ping &>/dev/null; then
        bedrock-ping "$host" "$port" >/dev/null 2>&1
    elif command -v mcstatus &>/dev/null; then
        mcstatus "$host:$port" ping >/dev/null 2>&1
    else
        check_port "$host" "$port"
    fi
}

check_java() {
    local host="$1" port="$2"

    if command -v mcstatus &>/dev/null; then
        mcstatus "$host:$port" ping >/dev/null 2>&1
    else
        check_port "$host" "$port"
    fi
}

get_failures() {
    local server_id="$1"
    local state_file="${STATE_DIR}/${server_id}.failures"
    if [ -f "$state_file" ]; then
        cat "$state_file"
    else
        echo "0"
    fi
}

set_failures() {
    local server_id="$1" count="$2"
    echo "$count" > "${STATE_DIR}/${server_id}.failures"
}

reset_failures() {
    local server_id="$1"
    echo "0" > "${STATE_DIR}/${server_id}.failures"
}

check_server() {
    local server_id="$1"
    local role
    role=$(get_server_config "$server_id" "ROLE")
    local host
    host=$(get_server_config "$server_id" "HOST")
    local port
    port=$(get_server_config "$server_id" "PORT")
    local type
    type=$(get_server_config "$server_id" "TYPE")
    local name
    name=$(get_server_config "$server_id" "NAME")

    local healthy=false

    if ! is_server_running "$server_id"; then
        log warn "Server $server_id ($name) process is not running"
        local failures
        failures=$(get_failures "$server_id")
        failures=$((failures + 1))
        set_failures "$server_id" "$failures"

        if [ "$failures" -ge "$MAX_FAILURES" ]; then
            log error "Server $server_id ($name) exceeded failure threshold ($failures >= $MAX_FAILURES)"
            return 1
        fi
        return 0
    fi

    case "$type" in
        bedrock)
            if check_bedrock "$host" "$port"; then
                healthy=true
            fi
            ;;
        java)
            if check_java "$host" "$port"; then
                healthy=true
            fi
            ;;
        *)
            if check_port "$host" "$port"; then
                healthy=true
            fi
            ;;
    esac

    if $healthy; then
        reset_failures "$server_id"
        log info "Server $server_id ($name) is HEALTHY"
        return 0
    else
        local failures
        failures=$(get_failures "$server_id")
        failures=$((failures + 1))
        set_failures "$server_id" "$failures"
        log warn "Server $server_id ($name) health check failed (failures: $failures/$MAX_FAILURES)"

        if [ "$failures" -ge "$MAX_FAILURES" ]; then
            log error "Server $server_id ($name) exceeded failure threshold"
            return 1
        fi
        return 0
    fi
}

run_check_cycle() {
    log info "Running health check cycle..."

    local failed_primaries=()

    for sid in $(get_all_server_ids); do
        local enabled
        enabled=$(get_server_config "$sid" "ENABLED")
        [ "$enabled" != "true" ] && continue

        local role
        role=$(get_server_config "$sid" "ROLE")

        if ! check_server "$sid"; then
            if [ "$role" == "primary" ]; then
                failed_primaries+=("$sid")
            fi
        fi
    done

    if [ ${#failed_primaries[@]} -gt 0 ]; then
        for failed_id in "${failed_primaries[@]}"; do
            log error "FAILOVER TRIGGERED for $failed_id"
            "${SCRIPT_DIR}/failover.sh" failover "$failed_id"
        done
    fi
}

# --- Main ---

case "${1:---daemon}" in
    --once)
        run_check_cycle
        ;;
    --daemon)
        log info "Health check daemon started (interval: ${HEALTH_CHECK_INTERVAL}s)"
        while true; do
            run_check_cycle || true
            sleep "$HEALTH_CHECK_INTERVAL"
        done
        ;;
    *)
        run_check_cycle
        ;;
esac
