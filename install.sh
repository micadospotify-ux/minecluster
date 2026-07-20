#!/usr/bin/env bash
# MineCluster - Minecraft Server Cluster Installer
# Detects distro and installs all dependencies

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

INSTALL_DIR="/opt/minecluster"
MC_USER="minecraft"
MC_GROUP="minecraft"
JAVA_VERSION=21
BEDROCK_VERSION="1.21.50"
GEYSER_VERSION="latest"

log()   { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
err()   { echo -e "${RED}[ERROR]${NC} $1"; }
info()  { echo -e "${CYAN}[i]${NC} $1"; }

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
    elif command -v pacman &>/dev/null && [[ "$DISTRO_ID" == "arch" ]] || [[ "$DISTRO_ID" == "manjaro" ]] || [[ "$DISTRO_LIKE" == *"arch"* ]]; then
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
                python python-pip libcurl-compat openssl libstdc++5 gcc-libs glibc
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
        apt)
            $PKG_INSTALL openjdk-"$JAVA_VERSION"-jdk-headless
            ;;
        dnf|yum)
            $PKG_INSTALL java-"$JAVA_VERSION"-openjdk-headless
            ;;
        pacman)
            $PKG_INSTALL jdk"$JAVA_VERSION"-openjdk
            ;;
        zypper)
            $PKG_INSTALL java-"$JAVA_VERSION"-openjdk-headless
            ;;
        apk)
            $PKG_INSTALL openjdk"$JAVA_VERSION"
            ;;
    esac

    if ! command -v java &>/dev/null; then
        err "Java installation failed"
        exit 1
    fi
    info "Java installed: $(java -version 2>&1 | head -n1)"
}

install_bedrock_server() {
    log "Installing Bedrock Dedicated Server v${BEDROCK_VERSION}..."

    local BDS_DIR="${INSTALL_DIR}/servers/bedrock-primary"
    mkdir -p "$BDS_DIR"

    local BDS_URL="https://www.minecraft.net/bedrockdedicatedserver/bin-linux/bedrock-server-${BEDROCK_VERSION}.zip"

    if [ -f "${BDS_DIR}/bedrock_server" ]; then
        info "Bedrock server binary already exists."
    else
        info "Downloading Bedrock Dedicated Server..."
        wget -q --show-progress -O /tmp/bedrock-server.zip "$BDS_URL" || {
            err "Failed to download Bedrock server. You may need to download manually from:"
            err "  https://www.minecraft.net/en-us/download/server/bedrock"
            err "Place the zip at /tmp/bedrock-server.zip and re-run this script."
            warn "Creating placeholder directory anyway..."
            mkdir -p "$BDS_DIR"
            return 0
        }
        unzip -o /tmp/bedrock-server.zip -d "$BDS_DIR"
        rm -f /tmp/bedrock-server.zip
        chmod +x "${BDS_DIR}/bedrock_server"
    fi

    info "Bedrock server installed at ${BDS_DIR}"
}

install_paper_java() {
    log "Installing Paper MC (Java server for crossplay via Geyser)..."

    local PAPER_DIR="${INSTALL_DIR}/servers/java-primary"
    mkdir -p "$PAPER_DIR"

    local PAPER_API
    PAPER_API=$(curl -s https://api.papermc.io/v2/projects/paper/versions/"${JAVA_VERSION}"/builds | jq -r '.builds[-1].build // empty')

    if [ -z "$PAPER_API" ]; then
        warn "Could not fetch latest Paper build. Downloading manually..."
        return 0
    fi

    local PAPER_JAR="paper-${JAVA_VERSION}-${PAPER_API}.jar"
    local PAPER_URL="https://api.papermc.io/v2/projects/paper/versions/${JAVA_VERSION}/builds/${PAPER_API}/downloads/${PAPER_JAR}"

    if [ -f "${PAPER_DIR}/paper.jar" ]; then
        info "Paper jar already exists."
    else
        wget -q --show-progress -O "${PAPER_DIR}/paper.jar" "$PAPER_URL"
        chmod +x "${PAPER_DIR}/paper.jar"
    fi

    info "Paper installed at ${PAPER_DIR}"
}

install_geyser() {
    log "Installing Geyser (Bedrock<->Java bridge)..."

    local PAPER_DIR="${INSTALL_DIR}/servers/java-primary"
    mkdir -p "${PAPER_DIR}/plugins"

    if [ -f "${PAPER_DIR}/plugins/Geyser-Spigot.jar" ]; then
        info "Geyser plugin already exists."
    else
        local GEYSER_URL
        if [ "$GEYSER_VERSION" == "latest" ]; then
            GEYSER_URL=$(curl -s https://api.github.com/repos/GeyserMC/Geyser/releases/latest | jq -r '.assets[] | select(.name | test("Spigot")) | .browser_download_url' || true)
        fi

        if [ -z "$GEYSER_URL" ]; then
            warn "Could not auto-download Geyser. Download from https://geysermc.org/download"
            warn "Place Geyser-Spigot.jar in ${PAPER_DIR}/plugins/"
        else
            wget -q --show-progress -O "${PAPER_DIR}/plugins/Geyser-Spigot.jar" "$GEYSER_URL"
        fi
    fi

    if [ -f "${PAPER_DIR}/plugins/Geyser-Spigot.jar" ]; then
        info "Geyser installed."
    fi
}

install_floodgate() {
    log "Installing Floodgate (auth bypass for Bedrock clients)..."

    local PAPER_DIR="${INSTALL_DIR}/servers/java-primary"

    if [ -f "${PAPER_DIR}/plugins/floodgate-spigot.jar" ]; then
        info "Floodgate already exists."
        return 0
    fi

    local FLOOD_URL
    FLOOD_URL=$(curl -s https://api.github.com/repos/GeyserMC/Floodgate/releases/latest | jq -r '.assets[] | select(.name | test("Spigot")) | .browser_download_url' || true)

    if [ -n "$FLOOD_URL" ]; then
        wget -q --show-progress -O "${PAPER_DIR}/plugins/floodgate-spigot.jar" "$FLOOD_URL"
    else
        warn "Could not auto-download Floodgate. Download from https://ci.opencollab.dev/job/Floodgate/"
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

    mkdir -p "$INSTALL_DIR"/{config,scripts,logs,worlds,servers,backups,state,run}
    mkdir -p "${INSTALL_DIR}/servers"/{bedrock-primary,bedrock-backup-1,java-primary,java-backup-1}

    chown -R "${MC_USER}:${MC_GROUP}" "$INSTALL_DIR"
}

install_cluster_scripts() {
    log "Installing cluster management scripts..."

    local SCRIPT_DIR
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

    cp -v "${SCRIPT_DIR}/scripts/"*.sh "${INSTALL_DIR}/scripts/"
    cp -v "${SCRIPT_DIR}/config/"*.conf "${INSTALL_DIR}/config/"
    cp -v "${SCRIPT_DIR}/templates/"* "${INSTALL_DIR}/config/templates/" 2>/dev/null || true
    mkdir -p "${INSTALL_DIR}/config/templates"
    cp -v "${SCRIPT_DIR}/templates/"* "${INSTALL_DIR}/config/templates/"

    chmod +x "${INSTALL_DIR}/scripts/"*.sh

    chown -R "${MC_USER}:${MC_GROUP}" "$INSTALL_DIR"
    info "Scripts installed to ${INSTALL_DIR}/scripts/"
}

install_systemd() {
    if [ ! -d /run/systemd/system ]; then
        warn "Systemd not detected. Skipping service installation."
        warn "You will need to start services manually."
        return 0
    fi

    log "Installing systemd services..."

    local SCRIPT_DIR
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

    cp -v "${SCRIPT_DIR}/systemd/mc-cluster.service" /etc/systemd/system/
    cp -v "${SCRIPT_DIR}/systemd/mc-server@.service" /etc/systemd/system/
    cp -v "${SCRIPT_DIR}/systemd/mc-healthcheck.service" /etc/systemd/system/
    cp -v "${SCRIPT_DIR}/systemd/mc-healthcheck.timer" /etc/systemd/system/
    cp -v "${SCRIPT_DIR}/systemd/mc-sync.service" /etc/systemd/system/
    cp -v "${SCRIPT_DIR}/systemd/mc-sync.timer" /etc/systemd/system/
    cp -v "${SCRIPT_DIR}/systemd/mc-discovery.service" /etc/systemd/system/

    systemctl daemon-reload

    info "Systemd services installed."
    info "Enable with: systemctl enable --now mc-cluster"
}

setup_ssh_keys() {
    log "Setting up SSH keys for cross-node sync..."

    local SSH_DIR="/home/${MC_USER}/.ssh"
    mkdir -p "$SSH_DIR"
    chmod 700 "$SSH_DIR"

    if [ ! -f "${SSH_DIR}/id_ed25519" ]; then
        sudo -u "$MC_USER" ssh-keygen -t ed25519 -f "${SSH_DIR}/id_ed25519" -N "" -C "minecluster@$(hostname)"
        info "SSH key generated."
        warn "Copy this public key to all cluster nodes:"
        cat "${SSH_DIR}/id_ed25519.pub"
    else
        info "SSH key already exists."
    fi

    chown -R "${MC_USER}:${MC_GROUP}" "$SSH_DIR"
}

setup_cron_sync() {
    log "Setting up hourly world sync cron job..."

    local CRON_LINE="0 * * * * ${INSTALL_DIR}/scripts/sync-worlds.sh >> ${INSTALL_DIR}/logs/sync.log 2>&1"

    if ! sudo -u "$MC_USER" crontab -l 2>/dev/null | grep -q "sync-worlds.sh"; then
        (sudo -u "$MC_USER" crontab -l 2>/dev/null; echo "$CRON_LINE") | sudo -u "$MC_USER" crontab -
        info "Cron job installed for hourly sync."
    else
        info "Sync cron job already exists."
    fi
}

print_summary() {
    echo ""
    echo -e "${GREEN}============================================${NC}"
    echo -e "${GREEN}  MineCluster Installation Complete!${NC}"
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
    echo -e "  Or start manually:"
    echo -e "  ${CYAN}${INSTALL_DIR}/scripts/discovery.sh start${NC}"
    echo -e "  ${CYAN}${INSTALL_DIR}/scripts/server-manager.sh start-all${NC}"
    echo ""
    echo -e "  ${YELLOW}Discovery:${NC}"
    echo -e "  Scan LAN:    ${CYAN}${INSTALL_DIR}/scripts/discovery.sh scan${NC}"
    echo -e "  Show nodes:  ${CYAN}${INSTALL_DIR}/scripts/discovery.sh status${NC}"
    echo -e "  Auto-import: ${CYAN}${INSTALL_DIR}/scripts/discovery.sh export${NC}"
    echo ""
}

main() {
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
    install_cluster_scripts
    install_systemd
    setup_ssh_keys
    setup_cron_sync
    print_summary
}

main "$@"
