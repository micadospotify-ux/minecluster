#!/usr/bin/env bash
# MineCluster - Minecraft Server Cluster Installer
# Usage: install.sh [--update] [--help]

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

INSTALL_DIR="/opt/minecluster"
MC_USER="minecraft"
MC_GROUP="minecraft"
JAVA_VERSION=21
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPDATE_MODE=false

log()   { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
err()   { echo -e "${RED}[ERROR]${NC} $1"; }
info()  { echo -e "${CYAN}[i]${NC} $1"; }

usage() {
    cat <<EOF
MineCluster Installer

Usage: $(basename "$0") [OPTIONS]

Options:
  --update    Update an existing installation (scripts + configs only)
  --help      Show this help message

After install:
  systemctl enable --now mc-discovery mc-cluster
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --update) UPDATE_MODE=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) err "Unknown option: $1"; usage; exit 1 ;;
        esac
    done
}

detect_distro() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        DISTRO_ID="${ID}"
        DISTRO_LIKE="${ID_LIKE:-}"
        DISTRO_VERSION="${VERSION_ID:-}"
        DISTRO_NAME="${PRETTY_NAME:-$ID}"
    elif [ -f /etc/lsb-release ]; then
        . /etc/lsb-release
        DISTRO_ID=$(echo "${DISTRIB_ID}" | tr '[:upper:]' '[:lower:]')
        DISTRO_VERSION="${DISTRIB_RELEASE}"
        DISTRO_NAME="${DISTRIB_DESCRIPTION}"
    else
        err "Cannot detect Linux distribution"
        exit 1
    fi
    info "Detected: $DISTRO_NAME"
}

detect_package_manager() {
    if command -v apt-get &>/dev/null && { [[ "$DISTRO_ID" == "debian" ]] || [[ "$DISTRO_ID" == "ubuntu" ]] || [[ "$DISTRO_LIKE" == *"debian"* ]]; }; then
        PKG_MGR="apt"
        PKG_INSTALL="apt-get install -y"
        PKG_UPDATE="apt-get update -y"
    elif command -v dnf &>/dev/null && { [[ "$DISTRO_ID" == "fedora" ]] || [[ "$DISTRO_ID" == "rhel" ]] || [[ "$DISTRO_ID" == "almalinux" ]] || [[ "$DISTRO_ID" == "rocky" ]] || [[ "$DISTRO_LIKE" == *"rhel"* ]]; }; then
        PKG_MGR="dnf"
        PKG_INSTALL="dnf install -y"
        PKG_UPDATE="dnf check-update || true"
    elif command -v yum &>/dev/null; then
        PKG_MGR="yum"
        PKG_INSTALL="yum install -y"
        PKG_UPDATE="yum check-update || true"
    elif command -v pacman &>/dev/null && { [[ "$DISTRO_ID" == "arch" ]] || [[ "$DISTRO_ID" == "manjaro" ]] || [[ "$DISTRO_LIKE" == *"arch"* ]]; }; then
        PKG_MGR="pacman"
        PKG_INSTALL="pacman -S --noconfirm"
        PKG_UPDATE="pacman -Sy"
    elif command -v zypper &>/dev/null; then
        PKG_MGR="zypper"
        PKG_INSTALL="zypper install -y"
        PKG_UPDATE="zypper refresh"
    elif command -v apk &>/dev/null; then
        PKG_MGR="apk"
        PKG_INSTALL="apk add"
        PKG_UPDATE="apk update"
    else
        err "Unsupported package manager. Install dependencies manually."
        exit 1
    fi
    info "Package manager: $PKG_MGR"
}

install_base_deps() {
    log "Installing base dependencies..."
    $PKG_UPDATE

    case "$PKG_MGR" in
        apt)
            $PKG_INSTALL curl wget git jq screen tmux rsync openssl unzip tar \
                python3 python3-pip libcurl4 libssl-dev libstdc++6 libgcc-s1
            ;;
        dnf|yum)
            $PKG_INSTALL curl wget git jq screen tmux rsync openssl unzip tar \
                python3 python3-pip libcurl openssl-libs libstdc++ libgcc glibc
            ;;
        pacman)
            $PKG_INSTALL curl wget git jq screen tmux rsync openssl unzip tar \
                python python-pip curl openssl gcc-libs
            ;;
        zypper)
            $PKG_INSTALL curl wget git jq screen tmux rsync openssl unzip tar \
                python3 python3-pip libcurl4 libopenssl3 libstdc++6
            ;;
        apk)
            $PKG_INSTALL curl wget git jq screen tmux rsync openssl unzip tar \
                python3 py3-pip libcurl libstdc++ gcc musl-libintl
            ;;
    esac
}

install_java() {
    log "Installing Java $JAVA_VERSION..."

    if command -v java &>/dev/null; then
        local current_version
        current_version=$(java -version 2>&1 | head -n1 | grep -oP '"\K[0-9]+' || echo "0")
        if [ "$current_version" -ge "$JAVA_VERSION" ]; then
            info "Java $current_version already installed, sufficient."
            return 0
        fi
        warn "Java $current_version found, need $JAVA_VERSION+"
    fi

    case "$PKG_MGR" in
        apt)     $PKG_INSTALL openjdk-"$JAVA_VERSION"-jdk-headless ;;
        dnf|yum) $PKG_INSTALL java-"$JAVA_VERSION"-openjdk-headless ;;
        pacman)  $PKG_INSTALL jdk"$JAVA_VERSION"-openjdk ;;
        zypper)  $PKG_INSTALL java-"$JAVA_VERSION"-openjdk-headless ;;
        apk)     $PKG_INSTALL openjdk"$JAVA_VERSION" ;;
    esac

    if ! command -v java &>/dev/null; then
        err "Java installation failed"
        exit 1
    fi
    info "Java installed: $(java -version 2>&1 | head -n1)"
}

install_bedrock_server() {
    log "Installing Bedrock Dedicated Server..."

    local BDS_DIR="${INSTALL_DIR}/servers/bedrock-primary"
    mkdir -p "$BDS_DIR"

    if [ -f "${BDS_DIR}/bedrock_server" ] && [ "${UPDATE_MODE}" == "false" ]; then
        info "Bedrock server binary already exists."
        return 0
    fi

    info "Fetching latest Bedrock server version..."

    local BDS_URL
    BDS_URL=$(curl -s -L "https://net-secondary.web.minecraft-services.net/api/v1.0/download/links" \
        -H "User-Agent: MineCluster/1.0" | \
        jq -r '.result.links[] | select(.downloadType=="serverBedrockLinux") | .downloadUrl' 2>/dev/null)

    if [ -z "$BDS_URL" ] || [ "$BDS_URL" == "null" ]; then
        warn "Could not fetch Bedrock download URL from API."
        warn "Falling back to GitHub metadata..."
        BDS_URL=$(curl -s "https://raw.githubusercontent.com/EndstoneMC/bedrock-server-data/main/data/release.json" \
            -H "User-Agent: MineCluster/1.0" | \
            jq -r '.binary.linux.url // empty' 2>/dev/null)
    fi

    if [ -z "$BDS_URL" ]; then
        err "Could not determine Bedrock server download URL."
        err "Download manually from: https://www.minecraft.net/en-us/download/server/bedrock"
        return 1
    fi

    info "Downloading from: $BDS_URL"
    wget -q --show-progress -O /tmp/bedrock-server.zip "$BDS_URL" || {
        err "Failed to download Bedrock server."
        return 1
    }

    unzip -o /tmp/bedrock-server.zip -d "$BDS_DIR"
    rm -f /tmp/bedrock-server.zip
    chmod +x "${BDS_DIR}/bedrock_server"

    info "Bedrock server installed at ${BDS_DIR}"
}

install_paper_java() {
    log "Installing Paper MC..."

    local PAPER_DIR="${INSTALL_DIR}/servers/java-primary"
    mkdir -p "$PAPER_DIR"

    if [ -f "${PAPER_DIR}/paper.jar" ] && [ "${UPDATE_MODE}" == "false" ]; then
        info "Paper jar already exists."
        return 0
    fi

    info "Fetching latest Paper version..."
    local PAPER_USER_AGENT="MineCluster/1.0"

    local LATEST_VERSION
    LATEST_VERSION=$(curl -s -H "User-Agent: $PAPER_USER_AGENT" \
        "https://fill.papermc.io/v3/projects/paper" | \
        jq -r '.versions | to_entries[0] | .value[0]' 2>/dev/null)

    if [ -z "$LATEST_VERSION" ] || [ "$LATEST_VERSION" == "null" ]; then
        err "Could not fetch latest Paper version"
        return 1
    fi

    info "Latest Paper version: $LATEST_VERSION"

    local STABLE_BUILD
    STABLE_BUILD=$(curl -s -H "User-Agent: $PAPER_USER_AGENT" \
        "https://fill.papermc.io/v3/projects/paper/versions/${LATEST_VERSION}/builds" | \
        jq -r 'map(select(.channel == "STABLE")) | .[0] | .downloads."server:default".url // empty' 2>/dev/null)

    if [ -z "$STABLE_BUILD" ] || [ "$STABLE_BUILD" == "null" ]; then
        warn "No stable build for $LATEST_VERSION, trying any build..."
        STABLE_BUILD=$(curl -s -H "User-Agent: $PAPER_USER_AGENT" \
            "https://fill.papermc.io/v3/projects/paper/versions/${LATEST_VERSION}/builds" | \
            jq -r '.[0].downloads."server:default".url // empty' 2>/dev/null)
    fi

    if [ -z "$STABLE_BUILD" ]; then
        err "Could not fetch Paper download URL"
        return 1
    fi

    info "Downloading Paper $LATEST_VERSION..."
    wget -q --show-progress -O "${PAPER_DIR}/paper.jar" "$STABLE_BUILD" || {
        err "Failed to download Paper server"
        return 1
    }
    chmod +x "${PAPER_DIR}/paper.jar"
    info "Paper installed at ${PAPER_DIR} (version $LATEST_VERSION)"
}

install_geyser() {
    log "Installing Geyser (Bedrock<->Java bridge)..."

    local PAPER_DIR="${INSTALL_DIR}/servers/java-primary"
    mkdir -p "${PAPER_DIR}/plugins"

    if [ -f "${PAPER_DIR}/plugins/Geyser-Spigot.jar" ] && [ "${UPDATE_MODE}" == "false" ]; then
        info "Geyser plugin already exists."
        return 0
    fi

    local GEYSER_URL
    GEYSER_URL=$(curl -sL "https://api.github.com/repos/GeyserMC/Geyser/releases/latest" \
        -H "Accept: application/vnd.github.v3+json" | \
        jq -r '[.assets[] | select(.name | test("Spigot"))][0].browser_download_url // empty' 2>/dev/null)

    if [ -z "$GEYSER_URL" ]; then
        warn "GitHub API failed, trying CI server..."
        GEYSER_URL="https://ci.opencollab.dev/job/GeyserMC/job/Geyser/job/master/lastSuccessfulBuild/artifact/build/libs/Geyser-Spigot.jar"
    fi

    wget -q --show-progress -O "${PAPER_DIR}/plugins/Geyser-Spigot.jar" "$GEYSER_URL" || {
        warn "Could not download Geyser. Place Geyser-Spigot.jar in ${PAPER_DIR}/plugins/"
    }

    [ -f "${PAPER_DIR}/plugins/Geyser-Spigot.jar" ] && info "Geyser installed."
}

install_floodgate() {
    log "Installing Floodgate (auth bypass for Bedrock clients)..."

    local PAPER_DIR="${INSTALL_DIR}/servers/java-primary"
    mkdir -p "${PAPER_DIR}/plugins"

    if [ -f "${PAPER_DIR}/plugins/floodgate-spigot.jar" ] && [ "${UPDATE_MODE}" == "false" ]; then
        info "Floodgate already exists."
        return 0
    fi

    local FLOOD_URL
    FLOOD_URL=$(curl -sL "https://api.github.com/repos/GeyserMC/Floodgate/releases/latest" \
        -H "Accept: application/vnd.github.v3+json" | \
        jq -r '[.assets[] | select(.name | test("Spigot"))][0].browser_download_url // empty' 2>/dev/null)

    if [ -z "$FLOOD_URL" ]; then
        warn "GitHub API failed, trying CI server..."
        FLOOD_URL="https://ci.opencollab.dev/job/Floodgate/job/master/lastSuccessfulBuild/artifact/spigot/build/libs/floodgate-spigot.jar"
    fi

    wget -q --show-progress -O "${PAPER_DIR}/plugins/floodgate-spigot.jar" "$FLOOD_URL" || {
        warn "Could not download Floodgate. Place floodgate-spigot.jar in ${PAPER_DIR}/plugins/"
    }

    [ -f "${PAPER_DIR}/plugins/floodgate-spigot.jar" ] && info "Floodgate installed."
}

copy_binaries_to_backups() {
    log "Copying server binaries to backup directories..."

    local primary_bedrock="${INSTALL_DIR}/servers/bedrock-primary"
    local backup_bedrock="${INSTALL_DIR}/servers/bedrock-backup-1"
    local primary_java="${INSTALL_DIR}/servers/java-primary"
    local backup_java="${INSTALL_DIR}/servers/java-backup-1"

    if [ -f "${primary_bedrock}/bedrock_server" ] && [ ! -f "${backup_bedrock}/bedrock_server" ]; then
        cp -v "${primary_bedrock}/bedrock_server" "${backup_bedrock}/bedrock_server"
        cp -v "${primary_bedrock}/server.properties" "${backup_bedrock}/server.properties" 2>/dev/null || true
        info "Bedrock binary copied to backup."
    fi

    if [ -f "${primary_java}/paper.jar" ] && [ ! -f "${backup_java}/paper.jar" ]; then
        cp -v "${primary_java}/paper.jar" "${backup_java}/paper.jar"
        mkdir -p "${backup_java}/plugins"
        cp -v "${primary_java}/plugins/"*.jar "${backup_java}/plugins/" 2>/dev/null || true
        info "Paper jar + plugins copied to backup."
    fi
}

setup_user() {
    log "Setting up minecraft user..."
    if ! id "$MC_USER" &>/dev/null; then
        useradd -r -m -d "${INSTALL_DIR}" -s /bin/bash "$MC_USER"
        info "Created user: $MC_USER"
    else
        info "User $MC_USER already exists."
    fi
}

setup_directories() {
    log "Setting up directories..."
    mkdir -p "$INSTALL_DIR"/{config,scripts,logs,worlds,servers,backups,state,run,config/templates}
    mkdir -p "${INSTALL_DIR}/servers"/{bedrock-primary,bedrock-backup-1,java-primary,java-backup-1}
    chown -R "${MC_USER}:${MC_GROUP}" "$INSTALL_DIR"
}

install_cluster_scripts() {
    log "Installing cluster management scripts..."

    cp -v "${SCRIPT_DIR}/scripts/"*.sh "${INSTALL_DIR}/scripts/"
    mkdir -p "${INSTALL_DIR}/config/templates"
    cp -v "${SCRIPT_DIR}/templates/"* "${INSTALL_DIR}/config/templates/"

    chmod +x "${INSTALL_DIR}/scripts/"*.sh
    chown -R "${MC_USER}:${MC_GROUP}" "$INSTALL_DIR"
    info "Scripts installed to ${INSTALL_DIR}/scripts/"
}

install_cluster_configs() {
    log "Installing cluster configs..."

    local CONF_DEST="${INSTALL_DIR}/config/cluster.conf"
    local SRV_DEST="${INSTALL_DIR}/config/servers.conf"

    if [ "${UPDATE_MODE}" == "true" ]; then
        for f in "$CONF_DEST" "$SRV_DEST"; do
            if [ -f "$f" ]; then
                cp "$f" "${f}.bak.$(date +%Y%m%d_%H%M%S)"
                info "Backed up: $f"
            fi
        done
    fi

    cp -v "${SCRIPT_DIR}/config/cluster.conf" "$CONF_DEST"
    cp -v "${SCRIPT_DIR}/config/servers.conf" "$SRV_DEST"

    chown -R "${MC_USER}:${MC_GROUP}" "${INSTALL_DIR}/config"
}

install_systemd() {
    if [ ! -d /run/systemd/system ]; then
        warn "Systemd not detected. Skipping service installation."
        return 0
    fi

    log "Installing systemd services..."

    local services=(
        mc-cluster.service
        "mc-server@.service"
        mc-healthcheck.service
        mc-healthcheck.timer
        mc-sync.service
        mc-sync.timer
        mc-discovery.service
    )

    for svc in "${services[@]}"; do
        if [ -f "${SCRIPT_DIR}/systemd/${svc}" ]; then
            cp -v "${SCRIPT_DIR}/systemd/${svc}" /etc/systemd/system/
        fi
    done

    systemctl daemon-reload
    info "Systemd services installed."
}

setup_ssh_keys() {
    log "Setting up SSH keys for cross-node sync..."

    local SSH_DIR="/home/${MC_USER}/.ssh"
    mkdir -p "$SSH_DIR"
    chown "${MC_USER}:${MC_GROUP}" "$SSH_DIR"
    chmod 700 "$SSH_DIR"

    local hc
    if command -v hostname &>/dev/null; then
        hc=$(hostname)
    elif [ -f /proc/sys/kernel/hostname ]; then
        hc=$(cat /proc/sys/kernel/hostname)
    else
        hc=$(uname -n)
    fi

    if [ ! -f "${SSH_DIR}/id_ed25519" ]; then
        sudo -u "$MC_USER" ssh-keygen -t ed25519 -f "${SSH_DIR}/id_ed25519" -N "" -C "minecluster@${hc}"
        info "SSH key generated."
        warn "Copy this public key to all cluster nodes:"
        cat "${SSH_DIR}/id_ed25519.pub"
    else
        info "SSH key already exists."
    fi

    chown -R "${MC_USER}:${MC_GROUP}" "$SSH_DIR"
}

print_summary() {
    echo ""
    echo -e "${GREEN}============================================${NC}"
    if [ "${UPDATE_MODE}" == "true" ]; then
        echo -e "${GREEN}  MineCluster Update Complete!${NC}"
    else
        echo -e "${GREEN}  MineCluster Installation Complete!${NC}"
    fi
    echo -e "${GREEN}============================================${NC}"
    echo ""
    echo -e "  Install dir:  ${CYAN}${INSTALL_DIR}${NC}"
    echo -e "  Config:       ${CYAN}${INSTALL_DIR}/config/cluster.conf${NC}"
    echo -e "  Scripts:      ${CYAN}${INSTALL_DIR}/scripts/${NC}"
    echo -e "  Logs:         ${CYAN}${INSTALL_DIR}/logs/${NC}"
    echo ""
    echo -e "  ${YELLOW}Next steps:${NC}"
    echo -e "  1. Edit ${CYAN}${INSTALL_DIR}/config/cluster.conf${NC}"
    echo -e "  2. Edit ${CYAN}${INSTALL_DIR}/config/servers.conf${NC}"
    echo -e "  3. Ensure all nodes use the same DISCOVERY_SECRET"
    echo -e "  4. Run: ${CYAN}systemctl enable --now mc-discovery mc-cluster${NC}"
    echo ""
    echo -e "  ${YELLOW}Commands:${NC}"
    echo -e "  Status:     ${CYAN}${INSTALL_DIR}/scripts/server-manager.sh status${NC}"
    echo -e "  Discovery:  ${CYAN}${INSTALL_DIR}/scripts/discovery.sh scan${NC}"
    echo -e "  Import:     ${CYAN}${INSTALL_DIR}/scripts/discovery.sh export${NC}"
    echo ""
}

run_update() {
    echo -e "${CYAN}MineCluster Updater${NC}"
    echo "==================="
    echo ""

    if [ ! -d "${INSTALL_DIR}" ]; then
        err "MineCluster is not installed at ${INSTALL_DIR}"
        err "Run a full install first: sudo ./install.sh"
        exit 1
    fi

    info "Updating MineCluster installation..."

    log "Backing up configs..."
    local backup_dir="${INSTALL_DIR}/backups/config_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$backup_dir"
    cp -v "${INSTALL_DIR}/config/cluster.conf" "$backup_dir/" 2>/dev/null || true
    cp -v "${INSTALL_DIR}/config/servers.conf" "$backup_dir/" 2>/dev/null || true
    info "Configs backed up to ${backup_dir}"

    log "Updating scripts..."
    cp -v "${SCRIPT_DIR}/scripts/"*.sh "${INSTALL_DIR}/scripts/"
    chmod +x "${INSTALL_DIR}/scripts/"*.sh

    log "Updating templates..."
    mkdir -p "${INSTALL_DIR}/config/templates"
    cp -v "${SCRIPT_DIR}/templates/"* "${INSTALL_DIR}/config/templates/"

    if [ -d /run/systemd/system ]; then
        log "Updating systemd services..."
        local services=(
            mc-cluster.service "mc-server@.service" mc-healthcheck.service
            mc-healthcheck.timer mc-sync.service mc-sync.timer mc-discovery.service
        )
        for svc in "${services[@]}"; do
            [ -f "${SCRIPT_DIR}/systemd/${svc}" ] && cp -v "${SCRIPT_DIR}/systemd/${svc}" /etc/systemd/system/
        done
        systemctl daemon-reload
    fi

    chown -R "${MC_USER}:${MC_GROUP}" "$INSTALL_DIR"

    echo ""
    echo -e "${GREEN}Update complete!${NC}"
    echo ""
    echo -e "  Configs backed up to: ${CYAN}${backup_dir}${NC}"
    echo -e "  Your existing configs are preserved."
    echo ""
    echo -e "  To apply: ${CYAN}systemctl restart mc-cluster${NC}"
    echo ""
}

run_cli_install() {
    echo -e "${CYAN}MineCluster Installer${NC}"
    echo "===================="
    echo ""

    detect_distro
    detect_package_manager
    install_base_deps
    install_java
    setup_user
    setup_directories
    install_bedrock_server
    install_paper_java
    install_geyser
    install_floodgate
    copy_binaries_to_backups
    install_cluster_scripts
    install_cluster_configs
    install_systemd
    setup_ssh_keys
    print_summary
}

main() {
    parse_args "$@"

    if [ "${UPDATE_MODE}" == "true" ]; then
        run_update
    else
        run_cli_install
    fi
}

main "$@"
