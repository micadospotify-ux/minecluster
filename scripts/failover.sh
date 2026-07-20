#!/usr/bin/env bash
# MineCluster - Failover Manager
# Handles promotion of backup servers when primaries fail
#
# Usage: failover.sh [failover <failed-server-id>]
#   Without args: runs automatic failover check
#   With failover <id>: handles specific server failure

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"
source "${BASE_DIR}/config/servers.conf"

mkdir -p "${STATE_DIR:-${BASE_DIR}/state}" "${LOGS_DIR}"
STATE_DIR="${BASE_DIR}/state"

log() {
    local level="$1"; shift
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [FAILOVER] [${level^^}] $*"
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

find_backup_for() {
    local failed_id="$1"
    local failed_world
    failed_world=$(get_server_config "$failed_id" "WORLD")
    local failed_type
    failed_type=$(get_server_config "$failed_id" "TYPE")

    for sid in $(get_all_server_ids); do
        local role
        role=$(get_server_config "$sid" "ROLE")
        local world
        world=$(get_server_config "$sid" "WORLD")
        local type
        type=$(get_server_config "$sid" "TYPE")
        local enabled
        enabled=$(get_server_config "$sid" "ENABLED")

        if [ "$role" == "backup" ] && \
           [ "$world" == "$failed_world" ] && \
           [ "$type" == "$failed_type" ] && \
           [ "$enabled" == "true" ]; then
            echo "$sid"
            return 0
        fi
    done

    return 1
}

perform_failover() {
    local failed_id="$1"
    local failed_name
    failed_name=$(get_server_config "$failed_id" "NAME")
    local failed_port
    failed_port=$(get_server_config "$failed_id" "PORT")

    log warn "Initiating failover for: $failed_id ($failed_name)"

    local backup_id
    if ! backup_id=$(find_backup_for "$failed_id"); then
        log error "No eligible backup found for $failed_id! Manual intervention required."
        echo "$failed_id" >> "${STATE_DIR}/unrecoverable.failures"
        return 1
    fi

    local backup_name
    backup_name=$(get_server_config "$backup_id" "NAME")

    log info "Found backup: $backup_id ($backup_name)"

    # 1. Sync world from shared storage to backup
    log info "Syncing world data to backup server..."
    "${SCRIPT_DIR}/sync-worlds.sh" sync-single "$backup_id" || {
        log warn "World sync failed, proceeding with existing data"
    }

    # 2. Stop backup if running (in old role)
    if is_server_running "$backup_id"; then
        log info "Stopping backup server for reconfiguration..."
        "${SCRIPT_DIR}/server-manager.sh" stop "$backup_id" 2>/dev/null || true
        sleep 2
    fi

    # 3. Update port if needed (backup takes primary's port)
    local backup_port
    backup_port=$(get_server_config "$backup_id" "PORT")

    if [ "$backup_port" != "$failed_port" ]; then
        log info "Updating backup port from $backup_port to $failed_port"
        sed -i "s/^SERVER_${backup_id}_PORT=.*/SERVER_${backup_id}_PORT=${failed_port}/" \
            "${BASE_DIR}/config/servers.conf"

        # Update server.properties for the backup
        local backup_dir
        backup_dir=$(get_server_config "$backup_id" "DIR")
        local props_file="${SERVERS_DIR}/${backup_dir}/server.properties"
        if [ -f "$props_file" ]; then
            sed -i "s/^server-port=.*/server-port=${failed_port}/" "$props_file"
        fi
    fi

    # 4. Promote backup to primary
    log info "Promoting $backup_id to PRIMARY..."
    sed -i "s/^SERVER_${backup_id}_ROLE=.*/SERVER_${backup_id}_ROLE=\"primary\"/" \
        "${BASE_DIR}/config/servers.conf"

    # 5. Demote failed server
    log info "Demoting $failed_id to BACKUP..."
    sed -i "s/^SERVER_${failed_id}_ROLE=.*/SERVER_${failed_id}_ROLE=\"backup\"/" \
        "${BASE_DIR}/config/servers.conf"

    # 6. Update ports for demoted server to backup port
    local backup_original_port
    backup_original_port=$(grep "^SERVER_${backup_id}_PORT" "${BASE_DIR}/config/servers.conf" | \
        grep -oP '=\K.*' || echo "")

    # 7. Start the promoted server
    log info "Starting promoted server $backup_id..."
    "${SCRIPT_DIR}/server-manager.sh" start "$backup_id"

    # 8. Record the event
    echo "$(date '+%Y-%m-%d %H:%M:%S') FAILOVER: $failed_id -> $backup_id" >> "${STATE_DIR}/failover.log"

    log info "============================================"
    log info "  FAILOVER COMPLETE"
    log info "  Failed: $failed_id ($failed_name)"
    log info "  Promoted: $backup_id ($backup_name)"
    log info "============================================"

    return 0
}

auto_failover_check() {
    log info "Running automatic failover check..."

    for sid in $(get_all_server_ids); do
        local role
        role=$(get_server_config "$sid" "ROLE")
        local enabled
        enabled=$(get_server_config "$sid" "ENABLED")

        [ "$enabled" != "true" ] && continue
        [ "$role" != "primary" ] && continue

        local failures_file="${STATE_DIR}/${sid}.failures"
        if [ -f "$failures_file" ]; then
            local failures
            failures=$(cat "$failures_file")
            if [ "$failures" -ge "$MAX_FAILURES" ]; then
                log warn "Primary $sid has $failures failures, attempting failover..."
                perform_failover "$sid"
            fi
        fi
    done
}

handle_recovery() {
    local recovered_id="$1"

    log info "Handling recovery of $recovered_id..."

    local role
    role=$(get_server_config "$recovered_id" "ROLE")

    if [ "$role" == "backup" ]; then
        log info "Recovered server $recovered_id is now a backup (correct state)"
        # Sync world to it so it's ready
        "${SCRIPT_DIR}/sync-worlds.sh" sync-single "$recovered_id" || true
        log info "World synced to recovered backup $recovered_id"
    fi

    # Reset failure count
    echo "0" > "${STATE_DIR}/${recovered_id}.failures"

    echo "$(date '+%Y-%m-%d %H:%M:%S') RECOVERY: $recovered_id" >> "${STATE_DIR}/failover.log"
}

# --- Main ---

case "${1:-auto}" in
    failover)
        [ -z "${2:-}" ] && { echo "Usage: $0 failover <server-id>"; exit 1; }
        perform_failover "$2"
        ;;
    recovery)
        [ -z "${2:-}" ] && { echo "Usage: $0 recovery <server-id>"; exit 1; }
        handle_recovery "$2"
        ;;
    auto)
        auto_failover_check
        ;;
    *)
        echo "Usage: $0 [failover|recovery|auto] [server-id]"
        exit 1
        ;;
esac
