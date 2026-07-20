#!/usr/bin/env bash
# MineCluster - World Synchronization
# Syncs world data between primary and backup servers
#
# Usage: sync-worlds.sh [sync-single <server-id>]
#   Without args: syncs all worlds to all backups
#   With sync-single: syncs world to a specific server

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"
source "${BASE_DIR}/config/servers.conf"

mkdir -p "${LOGS_DIR}" "${BACKUPS_DIR}"

log() {
    local level="$1"; shift
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [SYNC] [${level^^}] $*"
}

get_server_config() {
    local server_id="$1" field="$2"
    local var_name="SERVER_${server_id}_${field}"
    echo "${!var_name:-}"
}

get_all_server_ids() {
    compgen -v | grep -oP '^SERVER_\K[a-z0-9]+(?=_NAME)' | sort -u
}

get_world_files() {
    local world_name="$1"

    local world_dir="${SHARED_WORLD_DIR}/${world_name}"
    if [ -d "$world_dir" ]; then
        echo "$world_dir"
        return 0
    fi

    # Try to find world in any primary server
    for sid in $(get_all_server_ids); do
        local role
        role=$(get_server_config "$sid" "ROLE")
        local s_world
        s_world=$(get_server_config "$sid" "WORLD")
        local s_type
        s_type=$(get_server_config "$sid" "TYPE")

        if [ "$role" != "primary" ] || [ "$s_world" != "$world_name" ]; then
            continue
        fi

        local server_dir
        server_dir=$(get_server_config "$sid" "DIR")
        local full_dir="${SERVERS_DIR}/${server_dir}"

        case "$s_type" in
            bedrock)
                if [ -d "${full_dir}/worlds" ]; then
                    echo "${full_dir}/worlds"
                    return 0
                fi
                ;;
            java)
                # Check common Java world names
                for w in world worlds survival; do
                    if [ -d "${full_dir}/${w}" ]; then
                        echo "${full_dir}/${w}"
                        return 0
                    fi
                done
                ;;
        esac
    done

    return 1
}

get_server_world_dir() {
    local server_id="$1"
    local server_type
    server_type=$(get_server_config "$server_id" "TYPE")
    local server_dir
    server_dir=$(get_server_config "$server_id" "DIR")
    local world_name
    world_name=$(get_server_config "$server_id" "WORLD")
    local full_dir="${SERVERS_DIR}/${server_dir}"

    case "$server_type" in
        bedrock)
            echo "${full_dir}/worlds/${world_name}"
            ;;
        java)
            echo "${full_dir}/world"
            ;;
    esac
}

backup_world() {
    local world_name="$1"
    local timestamp
    timestamp=$(date '+%Y%m%d_%H%M%S')
    local backup_path="${BACKUPS_DIR}/${world_name}_${timestamp}.tar.gz"

    log info "Creating backup of world: $world_name"
    local world_dir="${SHARED_WORLD_DIR}/${world_name}"

    if [ ! -d "$world_dir" ]; then
        world_dir=$(get_world_files "$world_name") || {
            log warn "No world data found for $world_name to backup"
            return 1
        }
    fi

    tar -czf "$backup_path" -C "$(dirname "$world_dir")" "$(basename "$world_dir")" 2>/dev/null || {
        log error "Failed to create backup"
        return 1
    }

    log info "Backup created: $backup_path"

    # Prune old backups
    local count
    count=$(ls -1 "${BACKUPS_DIR}/${world_name}_"*.tar.gz 2>/dev/null | wc -l)
    if [ "$count" -gt "$BACKUP_RETENTION" ]; then
        ls -1t "${BACKUPS_DIR}/${world_name}_"*.tar.gz | tail -n +$((BACKUP_RETENTION + 1)) | xargs rm -f
        log info "Pruned old backups (kept $BACKUP_RETENTION)"
    fi
}

sync_rsync() {
    local src="$1" dst="$2"
    rsync -av --delete \
        --exclude='logs/' \
        --exclude='crash-reports/' \
        --exclude='*.log' \
        --exclude='*.pid' \
        --exclude='server.jar' \
        --exclude='paper.jar' \
        --exclude='bedrock_server' \
        "$src/" "$dst/"
}

sync_to_shared() {
    local world_name="$1"

    log info "Syncing primary world data to shared storage..."

    local primary_found=false
    for sid in $(get_all_server_ids); do
        local role
        role=$(get_server_config "$sid" "ROLE")
        [ "$role" != "primary" ] && continue

        local s_world
        s_world=$(get_server_config "$sid" "WORLD")
        [ "$s_world" != "$world_name" ] && continue

        local primary_dir
        primary_dir=$(get_server_world_dir "$sid")

        if [ -d "$primary_dir" ]; then
            local shared_dir="${SHARED_WORLD_DIR}/${world_name}"
            mkdir -p "$shared_dir"

            case "$SYNC_METHOD" in
                rsync)
                    sync_rsync "$primary_dir" "$shared_dir"
                    ;;
                scp)
                    cp -a "$primary_dir/"* "$shared_dir/" 2>/dev/null || true
                    ;;
            esac

            primary_found=true
            log info "Shared storage updated from $sid"
            break
        fi
    done

    if ! $primary_found; then
        log warn "No primary with world $world_name found to sync from"
        return 1
    fi
}

sync_to_backup() {
    local backup_id="$1"

    local world_name
    world_name=$(get_server_config "$backup_id" "WORLD")
    local backup_dir
    backup_dir=$(get_server_world_dir "$backup_id")
    local shared_dir="${SHARED_WORLD_DIR}/${world_name}"

    if [ ! -d "$shared_dir" ]; then
        log warn "Shared dir $shared_dir does not exist for world $world_name"
        return 1
    fi

    mkdir -p "$backup_dir"

    case "$SYNC_METHOD" in
        rsync)
            sync_rsync "$shared_dir" "$backup_dir"
            ;;
        scp)
            rsync -av --delete "$shared_dir/" "$backup_dir/"
            ;;
    esac

    log info "Synced world $world_name to backup $backup_id"
}

sync_cross_node() {
    local backup_id="$1"
    local backup_host
    backup_host=$(get_server_config "$backup_id" "HOST")

    [ "$backup_host" == "0.0.0.0" ] || [ "$backup_host" == "127.0.0.1" ] && return 0

    local world_name
    world_name=$(get_server_config "$backup_id" "WORLD")
    local shared_dir="${SHARED_WORLD_DIR}/${world_name}"
    local remote_dir="${SHARED_WORLD_DIR}/${world_name}"

    log info "Cross-node sync to ${backup_host}..."

    rsync -avz --delete \
        -e "ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10" \
        "$shared_dir/" \
        "${SYNC_USER}@${backup_host}:${remote_dir}/" || {
        log error "Cross-node sync failed for $backup_host"
        return 1
    }

    log info "Cross-node sync to $backup_host complete"
}

sync_all_worlds() {
    log info "Starting full world sync cycle..."

    # Get unique world names
    local worlds=()
    for sid in $(get_all_server_ids); do
        local enabled
        enabled=$(get_server_config "$sid" "ENABLED")
        [ "$enabled" != "true" ] && continue

        local world
        world=$(get_server_config "$sid" "WORLD")
        local found=false
        for w in "${worlds[@]:-}"; do
            [ "$w" == "$world" ] && { found=true; break; }
        done
        $found || worlds+=("$world")
    done

    for world in "${worlds[@]}"; do
        log info "=== Syncing world: $world ==="

        # Backup before sync
        backup_world "$world" || true

        # Sync from primary to shared
        sync_to_shared "$world" || continue

        # Sync from shared to each backup
        for sid in $(get_all_server_ids); do
            local role
            role=$(get_server_config "$sid" "ROLE")
            local s_world
            s_world=$(get_server_config "$sid" "WORLD")
            local enabled
            enabled=$(get_server_config "$sid" "ENABLED")

            [ "$enabled" != "true" ] && continue
            [ "$role" != "backup" ] && continue
            [ "$s_world" != "$world" ] && continue

            sync_to_backup "$sid" || true

            # Cross-node sync if needed
            sync_cross_node "$sid" || true
        done
    done

    log info "Full world sync cycle complete."
}

sync_single_server() {
    local server_id="$1"
    local role
    role=$(get_server_config "$server_id" "ROLE")

    if [ "$role" == "primary" ]; then
        local world
        world=$(get_server_config "$server_id" "WORLD")
        sync_to_shared "$world"
    elif [ "$role" == "backup" ]; then
        local world
        world=$(get_server_config "$server_id" "WORLD")
        sync_to_shared "$world" || true
        sync_to_backup "$server_id"
    fi
}

# --- Main ---

case "${1:-all}" in
    all)
        sync_all_worlds
        ;;
    sync-single)
        [ -z "${2:-}" ] && { echo "Usage: $0 sync-single <server-id>"; exit 1; }
        sync_single_server "$2"
        ;;
    backup)
        [ -z "${2:-}" ] && { echo "Usage: $0 backup <world-name>"; exit 1; }
        backup_world "$2"
        ;;
    *)
        echo "Usage: $0 [all|sync-single <id>|backup <world>]"
        exit 1
        ;;
esac
