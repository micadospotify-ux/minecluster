#!/usr/bin/env bash
# MineCluster - LAN Node Discovery
# Uses UDP broadcast to auto-discover cluster nodes on the same network
#
# Usage: discovery.sh <command>
#   start       - Start discovery daemon (broadcast + listen)
#   stop        - Stop discovery daemon
#   scan        - Single scan for nodes
#   status      - Show discovered nodes
#   export      - Export discovered nodes to servers.conf
#   nodes       - List known node IDs

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"

source "${BASE_DIR}/config/cluster.conf"

mkdir -p "${BASE_DIR}/state" "${BASE_DIR}/run" "${LOGS_DIR}"

STATE_DIR="${BASE_DIR}/state"
NODES_FILE="${STATE_DIR}/discovered-nodes.json"
PID_FILE="${BASE_DIR}/run/discovery.pid"
DISCOVERY_PID_FILE="${BASE_DIR}/run/discovery-broadcast.pid"

DISCOVERY_PORT="${DISCOVERY_PORT:-4711}"
DISCOVERY_SECRET="${DISCOVERY_SECRET:-minecluster}"
DISCOVERY_BROADCAST_INTERVAL="${DISCOVERY_BROADCAST_INTERVAL:-5}"
DISCOVERY_TIMEOUT="${DISCOVERY_TIMEOUT:-20}"

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] [DISCOVERY] $*"
}

get_broadcast_addr() {
    local iface="${DISCOVERY_INTERFACE:-}"

    if [ -n "$iface" ]; then
        ip -4 addr show "$iface" 2>/dev/null | grep -oP 'inet \K[0-9.]+/[0-9]+' | head -1
        return
    fi

    # Auto-detect: find the default route interface
    local default_iface
    default_iface=$(ip route show default 2>/dev/null | awk '{print $5}' | head -1)

    if [ -z "$default_iface" ]; then
        # Fallback: use first non-loopback interface
        default_iface=$(ip -o link show up | awk -F': ' '{print $2}' | grep -v lo | head -1)
    fi

    if [ -n "$default_iface" ]; then
        ip -4 addr show "$default_iface" 2>/dev/null | grep -oP 'inet \K[0-9.]+/[0-9]+' | head -1
    fi
}

calc_broadcast() {
    local cidr="$1"
    local ip="${cidr%%/*}"
    local bits="${cidr##*/}"

    if [ "$bits" -ge 32 ] || [ -z "$bits" ]; then
        echo "$ip"
        return
    fi

    local mask=$(( 0xFFFFFFFF << (32 - bits) ))
    local IFS='.'
    read -r i1 i2 i3 i4 <<< "$ip"
    local ip_num=$(( (i1 << 24) + (i2 << 16) + (i3 << 8) + i4 ))

    local broadcast_num=$(( (ip_num | ~mask) & 0xFFFFFFFF ))

    echo "$(( (broadcast_num >> 24) & 0xFF )).$(( (broadcast_num >> 16) & 0xFF )).$(( (broadcast_num >> 8) & 0xFF )).$(( broadcast_num & 0xFF ))"
}

get_local_ip() {
    local iface="${DISCOVERY_INTERFACE:-}"

    if [ -n "$iface" ]; then
        ip -4 addr show "$iface" 2>/dev/null | grep -oP 'inet \K[0-9.]+' | head -1
        return
    fi

    ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1
}

get_server_config_val() {
    local server_id="$1" field="$2"
    local var_name="SERVER_${server_id}_${field}"
    echo "${!var_name:-}"
}

build_heartbeat() {
    local local_ip
    local_ip=$(get_local_ip)

    local hostname
    hostname=$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n)

    # Gather info about local servers
    local server_list="[]"

    if [ -f "${BASE_DIR}/config/servers.conf" ]; then
        source "${BASE_DIR}/config/servers.conf" 2>/dev/null || true

        local servers_json=""
        compgen -v | grep -oP '^SERVER_\K[a-z0-9]+(?=_NAME)' | sort -u | while read -r sid; do
            local s_name s_role s_port s_type s_world s_host s_enabled
            s_name=$(get_server_config_val "$sid" "NAME")
            s_role=$(get_server_config_val "$sid" "ROLE")
            s_port=$(get_server_config_val "$sid" "PORT")
            s_type=$(get_server_config_val "$sid" "TYPE")
            s_world=$(get_server_config_val "$sid" "WORLD")
            s_host=$(get_server_config_val "$sid" "HOST")
            s_enabled=$(get_server_config_val "$sid" "ENABLED")

            [ "$s_enabled" != "true" ] && continue

            local entry="{\"id\":\"${sid}\",\"name\":\"${s_name}\",\"role\":\"${s_role}\",\"port\":${s_port},\"type\":\"${s_type}\",\"world\":\"${s_world}\",\"host\":\"${s_host}\"}"
            if [ -n "$servers_json" ]; then
                servers_json="${servers_json},${entry}"
            else
                servers_json="${entry}"
            fi
        done
        server_list="[${servers_json}]"
    fi

    local uptime=0
    if [ -f /proc/uptime ]; then
        uptime=$(cut -d. -f1 /proc/uptime)
    fi

    cat <<EOF
{
    "protocol": "minecluster",
    "version": 1,
    "secret": "${DISCOVERY_SECRET}",
    "node_id": "${NODE_ID}",
    "hostname": "${hostname}",
    "ip": "${local_ip}",
    "discovery_port": ${DISCOVERY_PORT},
    "cluster_name": "${CLUSTER_NAME}",
    "server_type": "${SERVER_TYPE}",
    "uptime": ${uptime},
    "servers": ${server_list},
    "timestamp": $(date +%s)
}
EOF
}

validate_heartbeat() {
    local data="$1"

    local protocol
    protocol=$(echo "$data" | jq -r '.protocol // empty' 2>/dev/null)

    [ "$protocol" != "minecluster" ] && return 1

    local secret
    secret=$(echo "$data" | jq -r '.secret // empty' 2>/dev/null)

    [ "$secret" != "$DISCOVERY_SECRET" ] && return 1

    local node_id
    node_id=$(echo "$data" | jq -r '.node_id // empty' 2>/dev/null)

    [ -z "$node_id" ] && return 1

    return 0
}

update_nodes_file() {
    local sender_ip="$1"
    local data="$2"

    local node_id
    node_id=$(echo "$data" | jq -r '.node_id')
    local timestamp
    timestamp=$(date +%s)

    if [ ! -f "$NODES_FILE" ]; then
        echo '{"nodes":{}}' > "$NODES_FILE"
    fi

    local existing
    existing=$(jq -r ".nodes[\"${node_id}\"].ip // empty" "$NODES_FILE" 2>/dev/null)

    # Merge the node data
    local tmp
    tmp=$(mktemp)

    jq --arg nid "$node_id" \
       --arg ip "$sender_ip" \
       --argjson data "$data" \
       --argjson ts "$timestamp" \
       '.nodes[$nid] = {
            ip: $ip,
            hostname: ($data.hostname // ""),
            node_id: $data.node_id,
            discovery_port: ($data.discovery_port // 4711),
            cluster_name: ($data.cluster_name // ""),
            server_type: ($data.server_type // ""),
            uptime: ($data.uptime // 0),
            servers: ($data.servers // []),
            last_seen: $ts,
            first_seen: (.nodes[$nid].first_seen // $ts)
        }' "$NODES_FILE" > "$tmp"

    mv "$tmp" "$NODES_FILE"

    if [ -z "$existing" ]; then
        log "NEW NODE DISCOVERED: $node_id ($sender_ip)"
    fi
}

prune_stale_nodes() {
    [ ! -f "$NODES_FILE" ] && return

    local now
    now=$(date +%s)
    local tmp
    tmp=$(mktemp)

    jq --argjson now "$now" --argjson timeout "$DISCOVERY_TIMEOUT" \
        '.nodes |= with_entries(select(
            (.value.last_seen + $timeout) > $now
        ))' "$NODES_FILE" > "$tmp"

    mv "$tmp" "$NODES_FILE"
}

detect_own_node() {
    local own_ip
    own_ip=$(get_local_ip)

    [ ! -f "$NODES_FILE" ] && return 1

    local own_node
    own_node=$(jq -r --arg ip "$own_ip" \
        'to_entries[] | select(.value.ip == $ip) | .key' "$NODES_FILE" 2>/dev/null)

    [ -n "$own_node" ] && echo "$own_node"
}

broadcast_heartbeat() {
    local cidr
    cidr=$(get_broadcast_addr)

    if [ -z "$cidr" ]; then
        log "ERROR: Could not detect network interface for broadcast"
        return 1
    fi

    local bcast
    bcast=$(calc_broadcast "$cidr")

    local heartbeat
    heartbeat=$(build_heartbeat)

    # Use Python for reliable UDP broadcast (socat/nc broadcast support varies)
    python3 -c "
import socket, json, sys
data = sys.argv[1].encode()
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
sock.settimeout(2)
sock.sendto(data, ('${bcast}', ${DISCOVERY_PORT}))
sock.close()
" "$heartbeat" 2>/dev/null || {
        # Fallback: use bash /dev/udp
        echo -n "$heartbeat" > /dev/udp/"${bcast}"/"${DISCOVERY_PORT}" 2>/dev/null || true
    }
}

listen_for_hearts() {
    log "Listening for discovery broadcasts on port $DISCOVERY_PORT..."

    python3 -c "
import socket, json, sys, os, time

PORT = ${DISCOVERY_PORT}
TIMEOUT = 2
SECRET = '${DISCOVERY_SECRET}'
STATE_DIR = '${STATE_DIR}'
NODES_FILE = '${NODES_FILE}'
PID_FILE = '${PID_DIR}/$$'

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
sock.bind(('', PORT))
sock.settimeout(TIMEOUT)

# Write PID
with open(PID_FILE, 'w') as f:
    f.write(str(os.getpid()))

def log_msg(msg):
    ts = time.strftime('%Y-%m-%d %H:%M:%S')
    print(f'[{ts}] [DISCOVERY] {msg}', flush=True)

def update_node(ip, data):
    import os
    if not os.path.exists(NODES_FILE):
        with open(NODES_FILE, 'w') as f:
            json.dump({'nodes': {}}, f)

    with open(NODES_FILE, 'r') as f:
        nodes = json.load(f)

    nid = data.get('node_id', '')
    if not nid:
        return

    now = int(time.time())
    is_new = nid not in nodes.get('nodes', {})

    nodes.setdefault('nodes', {})[nid] = {
        'ip': ip,
        'hostname': data.get('hostname', ''),
        'node_id': nid,
        'discovery_port': data.get('discovery_port', 4711),
        'cluster_name': data.get('cluster_name', ''),
        'server_type': data.get('server_type', ''),
        'uptime': data.get('uptime', 0),
        'servers': data.get('servers', []),
        'last_seen': now,
        'first_seen': nodes.get('nodes', {}).get(nid, {}).get('first_seen', now)
    }

    with open(NODES_FILE, 'w') as f:
        json.dump(nodes, f, indent=2)

    if is_new:
        log_msg(f'NEW NODE: {nid} ({ip})')
    else:
        nodes['nodes'][nid]['last_seen'] = now

def prune():
    try:
        with open(NODES_FILE, 'r') as f:
            nodes = json.load(f)
        now = int(time.time())
        timeout = ${DISCOVERY_TIMEOUT}
        before = len(nodes.get('nodes', {}))
        nodes['nodes'] = {k: v for k, v in nodes.get('nodes', {}).items()
                         if v.get('last_seen', 0) + timeout > now}
        after = len(nodes['nodes'])
        if before != after:
            log_msg(f'Pruned {before - after} stale nodes ({after} remaining)')
        with open(NODES_FILE, 'w') as f:
            json.dump(nodes, f, indent=2)
    except Exception:
        pass

last_prune = time.time()
PRUNE_INTERVAL = 30

log_msg(f'Listening on 0.0.0.0:{PORT}')

try:
    while True:
        try:
            data, addr = sock.recvfrom(65535)
            sender_ip = addr[0]

            try:
                heartbeat = json.loads(data.decode())
            except (json.JSONDecodeError, UnicodeDecodeError):
                continue

            if heartbeat.get('protocol') != 'minecluster':
                continue
            if heartbeat.get('secret') != SECRET:
                continue
            if heartbeat.get('node_id') == '${NODE_ID}':
                continue

            update_node(sender_ip, heartbeat)
        except socket.timeout:
            pass

        if time.time() - last_prune > PRUNE_INTERVAL:
            prune()
            last_prune = time.time()
except KeyboardInterrupt:
    pass
finally:
    sock.close()
    try:
        os.remove(PID_FILE)
    except OSError:
        pass
" &

    local listen_pid=$!
    echo "$listen_pid" > "$PID_FILE"
    log "Listener started with PID $listen_pid"
}

start_broadcast_loop() {
    log "Starting broadcast loop (interval: ${DISCOVERY_BROADCAST_INTERVAL}s)..."

    while true; do
        broadcast_heartbeat || true
        sleep "$DISCOVERY_BROADCAST_INTERVAL"
    done &
    echo $! > "$DISCOVERY_PID_FILE"
    log "Broadcaster started with PID $(cat "$DISCOVERY_PID_FILE")"
}

stop_discovery() {
    log "Stopping discovery services..."

    for pid_file in "$PID_FILE" "$DISCOVERY_PID_FILE"; do
        if [ -f "$pid_file" ]; then
            local pid
            pid=$(cat "$pid_file")
            if kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
            fi
            rm -f "$pid_file"
        fi
    done

    # Also kill by pattern
    pkill -f "minecluster.*listen" 2>/dev/null || true
    pkill -f "minecluster.*broadcast" 2>/dev/null || true

    log "Discovery stopped"
}

scan_once() {
    log "Sending discovery broadcast..."
    broadcast_heartbeat

    log "Waiting ${DISCOVERY_TIMEOUT}s for responses..."
    sleep "$DISCOVERY_TIMEOUT"

    prune_stale_nodes
    show_nodes
}

show_nodes() {
    echo ""
    echo "Discovered Cluster Nodes"
    echo "========================"

    if [ ! -f "$NODES_FILE" ]; then
        echo "  No nodes discovered yet."
        echo ""
        return
    fi

    local now
    now=$(date +%s)

    printf "  %-20s %-20s %-18s %-10s %-8s %s\n" \
        "NODE ID" "HOSTNAME" "IP" "UPTIME" "SERVERS" "LAST SEEN"

    jq -r --argjson now "$now" --argjson timeout "$DISCOVERY_TIMEOUT" \
        '.nodes | to_entries[] |
        select((.value.last_seen + $timeout) > $now) |
        "\(.key)\t\(.value.hostname)\t\(.value.ip)\t\(.value.uptime)\t\(.value.servers | length)\t\(.value.last_seen)"' \
        "$NODES_FILE" 2>/dev/null | \
    while IFS=$'\t' read -r nid hnip ip uptime srv_count last_seen; do
        local ago=$((now - last_seen))
        local uptime_str
        uptime_str=$(printf '%02d:%02d:%02d' $((uptime/3600)) $(( (uptime%3600)/60 )) $((uptime%60)))

        printf "  %-20s %-20s %-18s %-10s %-8s %ds ago\n" \
            "$nid" "$hnip" "$ip" "$uptime_str" "$srv_count" "$ago"
    done

    echo ""
}

export_to_config() {
    log "Exporting discovered nodes to servers.conf..."

    [ ! -f "$NODES_FILE" ] && { log "No nodes file found"; return 1; }

    local now
    now=$(date +%s)

    local own_ip
    own_ip=$(get_local_ip)

    local config_file="${BASE_DIR}/config/servers.conf"
    local backup="${config_file}.bak"
    cp "$config_file" "$backup" 2>/dev/null || true

    local node_index=0

    jq -r --argjson now "$now" --argjson timeout "$DISCOVERY_TIMEOUT" \
        '.nodes | to_entries[] |
        select((.value.last_seen + $timeout) > $now) |
        "\(.key)\t\(.value.ip)\t(.value.servers)"' \
        "$NODES_FILE" 2>/dev/null | \
    while IFS=$'\t' read -r node_id node_ip servers_json; do
        [ "$node_ip" == "$own_ip" ] && continue

        log "Node: $node_id ($node_ip)"

        echo "$servers_json" | jq -c '.[]' 2>/dev/null | while read -r srv; do
            local srv_id srv_name srv_role srv_port srv_type srv_world
            srv_id=$(echo "$srv" | jq -r '.id')
            srv_name=$(echo "$srv" | jq -r '.name')
            srv_role=$(echo "$srv" | jq -r '.role')
            srv_port=$(echo "$srv" | jq -r '.port')
            srv_type=$(echo "$srv" | jq -r '.type')
            srv_world=$(echo "$srv" | jq -r '.world')

            local prefixed_id="${node_id}_${srv_id}"

            if ! grep -q "^SERVER_${prefixed_id}_NAME=" "$config_file" 2>/dev/null; then
                log "  Adding server: $prefixed_id ($srv_name on $node_ip:$srv_port)"
                cat >> "$config_file" <<EOF

# --- Discovered: ${node_id} / ${srv_name} ---
SERVER_${prefixed_id}_NAME="${srv_name} (${node_id})"
SERVER_${prefixed_id}_ROLE="${srv_role}"
SERVER_${prefixed_id}_HOST="${node_ip}"
SERVER_${prefixed_id}_PORT=${srv_port}
SERVER_${prefixed_id}_TYPE="${srv_type}"
SERVER_${prefixed_id}_WORLD="${srv_world}"
SERVER_${prefixed_id}_ENABLED=true
SERVER_${prefixed_id}_DIR=""
EOF
            fi
        done

        node_index=$((node_index + 1))
    done

    log "Export complete. Config backed up to ${backup}"
}

# --- Main ---

usage() {
    echo "MineCluster Node Discovery"
    echo ""
    echo "Usage: $(basename "$0") <command>"
    echo ""
    echo "Commands:"
    echo "  start        Start discovery daemon (broadcast + listen)"
    echo "  stop         Stop discovery daemon"
    echo "  scan         Single broadcast scan and wait for responses"
    echo "  status       Show discovered nodes"
    echo "  export       Export discovered node servers to servers.conf"
    echo "  broadcast    Send a single broadcast packet"
    echo ""
    echo "Config (in cluster.conf):"
    echo "  DISCOVERY_PORT            UDP port (default: 4711)"
    echo "  DISCOVERY_SECRET          Shared secret for auth"
    echo "  DISCOVERY_INTERFACE       Network interface (auto-detect if empty)"
    echo "  DISCOVERY_BROADCAST_INTERVAL  Seconds between broadcasts (default: 5)"
    echo "  DISCOVERY_TIMEOUT         Seconds before node is stale (default: 20)"
}

case "${1:-help}" in
    start)
        stop_discovery 2>/dev/null || true
        listen_for_hearts
        sleep 1
        start_broadcast_loop
        log "Discovery daemon running"
        ;;
    stop)
        stop_discovery
        ;;
    scan)
        scan_once
        ;;
    status)
        prune_stale_nodes
        show_nodes
        ;;
    export)
        export_to_config
        ;;
    broadcast)
        broadcast_heartbeat
        ;;
    help|*)
        usage
        ;;
esac
