#!/usr/bin/env bash
# MineCluster - Start Server
# Starts a specific server instance with proper configuration
#
# Usage: start-server.sh <server-id>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"
source "${BASE_DIR}/config/servers.conf"

mkdir -p "${PID_DIR}" "${LOGS_DIR}"

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [START] $*"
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

generate_server_properties() {
    local server_id="$1"
    local server_dir="$2"

    local port
    port=$(get_server_config "$server_id" "PORT")
    local name
    name=$(get_server_config "$server_id" "NAME")
    local world
    world=$(get_server_config "$server_id" "WORLD")

    local props_file="${server_dir}/server.properties"
    local template="${BASE_DIR}/config/templates/server.properties"

    if [ -f "$template" ]; then
        cp "$template" "$props_file"
        sed -i "s/%%SERVER_PORT%%/$port/g" "$props_file"
        sed -i "s/%%SERVER_NAME%%/$name/g" "$props_file"
        sed -i "s/%%WORLD_NAME%%/$world/g" "$props_file"
    else
        cat > "$props_file" <<EOF
server-port=$port
server-name=$name
level-name=$world
level-type=DEFAULT
max-players=20
gamemode=survival
difficulty=normal
allow-cheats=false
online-mode=true
view-distance=32
simulation-distance=16
broadcast-console-to-ops=true
broadcast-rcon-to-ops=true
enable-query=false
enable-rcon=${ENABLE_RCON}
rcon.password=${RCON_PASSWORD}
rcon.port=$((port + 10000))
EOF
    fi

    log "Generated server.properties for $server_id"
}

generate_geyser_config() {
    local server_dir="$1"

    local geyser_dir="${server_dir}/plugins/Geyser-Spigot"
    mkdir -p "$geyser_dir"

    local config="${geyser_dir}/config.yml"
    if [ ! -f "$config" ]; then
        cat > "$config" <<'GEOF'
bedrock:
  port: 19132
  motd: "MineCluster Crossplay Server"
  server-name: "MineCluster"
  auth-type: floodgate
  compression-level: 0

java:
  address: 127.0.0.1
  port: 25565

user:
  add-prefix: true

floodgate:
  key-file: /opt/minecluster/config/floodgate_public_key.pem

metrics:
  enabled: false
GEOF
        log "Generated Geyser config"
    fi
}

update_geyser_port() {
    local server_id="$1"
    local server_dir="$2"

    local port
    port=$(get_server_config "$server_id" "PORT")

    local config="${server_dir}/plugins/Geyser-Spigot/config.yml"
    if [ -f "$config" ]; then
        # Geyser bedrock port is typically server_port - 6333
        local geyser_port=$((port + 6333))
        sed -i "s/port:.*/port: $geyser_port/" "$config"
    fi
}

start_bedrock() {
    local server_id="$1"
    local server_dir_name
    server_dir_name=$(get_server_config "$server_id" "DIR")
    local full_dir="${SERVERS_DIR}/${server_dir_name}"
    local log_file="${LOGS_DIR}/${server_id}.log"

    if [ ! -f "${full_dir}/bedrock_server" ]; then
        log "ERROR: bedrock_server not found in ${full_dir}"
        return 1
    fi

    # Ensure server.properties is up to date
    generate_server_properties "$server_id" "$full_dir"

    # Fix permissions
    chmod +x "${full_dir}/bedrock_server"

    log "Starting Bedrock server in ${full_dir}"

    # Start in a detached screen session
    if command -v screen &>/dev/null; then
        screen -dmS "mc-${server_id}" \
            bash -c "cd '${full_dir}' && ./bedrock_server > '${log_file}' 2>&1; echo \$! > '${PID_DIR}/${server_id}.pid'"
        sleep 2
        # screen might have forked, get the real PID
        local real_pid
        real_pid=$(pgrep -f "bedrock_server" | head -1 || echo "")
        if [ -n "$real_pid" ]; then
            echo "$real_pid" > "${PID_DIR}/${server_id}.pid"
        fi
    else
        cd "$full_dir"
        nohup ./bedrock_server > "$log_file" 2>&1 &
        echo $! > "${PID_DIR}/${server_id}.pid"
    fi

    log "Bedrock server $server_id started"
}

start_java() {
    local server_id="$1"
    local server_dir_name
    server_dir_name=$(get_server_config "$server_id" "DIR")
    local full_dir="${SERVERS_DIR}/${server_dir_name}"
    local log_file="${LOGS_DIR}/${server_id}.log"

    if [ ! -f "${full_dir}/paper.jar" ]; then
        log "ERROR: paper.jar not found in ${full_dir}"
        return 1
    fi

    # Generate configs
    generate_server_properties "$server_id" "$full_dir"
    generate_geyser_config "$full_dir"
    update_geyser_port "$server_id" "$full_dir"

    # Accept EULA
    if [ ! -f "${full_dir}/eula.txt" ]; then
        echo "eula=true" > "${full_dir}/eula.txt"
    fi

    log "Starting Java/Paper server in ${full_dir}"

    if command -v screen &>/dev/null; then
        screen -dmS "mc-${server_id}" \
            bash -c "cd '${full_dir}' && java -Xms${JAVA_MIN_MEM} -Xmx${JAVA_MAX_MEM} \
                -Dcom.mojang.eula.agree=true \
                -jar paper.jar --nogui \
                > '${log_file}' 2>&1; echo \$! > '${PID_DIR}/${server_id}.pid'"
        sleep 3
        local real_pid
        real_pid=$(pgrep -f "paper.jar.*${server_id}" | head -1 || \
                   pgrep -f "paper.jar" | head -1 || echo "")
        if [ -n "$real_pid" ]; then
            echo "$real_pid" > "${PID_DIR}/${server_id}.pid"
        fi
    else
        cd "$full_dir"
        nohup java -Xms"${JAVA_MIN_MEM}" -Xmx"${JAVA_MAX_MEM}" \
            -Dcom.mojang.eula.agree=true \
            -jar paper.jar --nogui \
            > "$log_file" 2>&1 &
        echo $! > "${PID_DIR}/${server_id}.pid"
    fi

    log "Java server $server_id started"
}

# --- Main ---

SERVER_ID="${1:-}"
if [ -z "$SERVER_ID" ]; then
    echo "Usage: $(basename "$0") <server-id>"
    echo ""
    echo "Available server IDs:"
    compgen -v | grep -oP '^SERVER_\K[a-z0-9]+(?=_NAME)' | sort -u | while read -r sid; do
        local_type=$(echo "${!sid}")
        echo "  $sid"
    done
    exit 1
fi

# Verify server exists
if [ -z "$(get_server_config "$SERVER_ID" "NAME")" ]; then
    log "ERROR: Unknown server ID: $SERVER_ID"
    exit 1
fi

if is_server_running "$SERVER_ID"; then
    log "Server $SERVER_ID is already running"
    exit 0
fi

SERVER_TYPE=$(get_server_config "$SERVER_ID" "TYPE")

case "$SERVER_TYPE" in
    bedrock)
        start_bedrock "$SERVER_ID"
        ;;
    java)
        start_java "$SERVER_ID"
        ;;
    *)
        log "ERROR: Unknown server type: $SERVER_TYPE"
        exit 1
        ;;
esac
