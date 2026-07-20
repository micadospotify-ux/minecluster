# MineCluster

A Minecraft server cluster system with automatic failover, hourly world sync, LAN auto-discovery, and crossplay support (Bedrock + Java). Runs entirely on systemd, no cron required.

## Features

- **Automatic failover** — If a primary server goes down, a backup is promoted automatically
- **World sync** — Hourly rsync-based world synchronization across nodes with backup rotation
- **LAN auto-discovery** — UDP broadcast protocol finds cluster nodes on the same network
- **Crossplay** — Paper + Geyser + Floodgate lets Bedrock clients connect to Java servers
- **Multi-distro** — Installer detects and supports Arch, Debian, Ubuntu, Fedora, RHEL, Alpine
- **Systemd managed** — All services run under systemd, no cron or external process managers

## Quick Start

```bash
git clone https://github.com/YOUR_USER/minecluster.git
cd minecluster
sudo ./install.sh
```

Edit the config:

```bash
sudo nano /opt/minecluster/config/cluster.conf
sudo nano /opt/minecluster/config/servers.conf
```

Start the cluster:

```bash
sudo systemctl enable --now mc-discovery mc-cluster
```

## Updating

```bash
cd minecluster
sudo ./install.sh --update
sudo systemctl restart mc-cluster
```

Configs are backed up before being overwritten.

## Project Structure

```
minecluster/
├── install.sh              # Multi-distro installer
├── config/
│   ├── cluster.conf        # Cluster-wide settings
│   └── servers.conf        # Server definitions (primary/backup)
├── scripts/
│   ├── server-manager.sh   # Main orchestrator (start/stop/status/promote/demote)
│   ├── health-check.sh     # Continuous health monitoring
│   ├── failover.sh         # Auto-promotes backups on failure
│   ├── sync-worlds.sh      # Rsync world synchronization
│   ├── start-server.sh     # Server lifecycle management
│   ├── stop-server.sh      # Graceful shutdown
│   └── discovery.sh        # UDP broadcast LAN auto-discovery
├── systemd/
│   ├── mc-cluster.service       # Main cluster manager
│   ├── mc-server@.service       # Individual server template
│   ├── mc-healthcheck.service   # Health check daemon
│   ├── mc-healthcheck.timer     # Runs health check periodically
│   ├── mc-sync.service          # World sync trigger
│   ├── mc-sync.timer            # Hourly sync schedule
│   └── mc-discovery.service     # LAN discovery daemon
├── templates/
│   ├── server.properties        # Java server config template
│   ├── bedrock-server.properties
│   └── geyser-config.yml        # Geyser bridge config template
├── logs/
├── worlds/
├── backups/
└── state/
```

## Configuration

### cluster.conf

| Variable | Default | Description |
|---|---|---|
| `CLUSTER_NAME` | `MineCluster` | Cluster identifier |
| `SERVER_TYPE` | `crossplay` | `bedrock` or `crossplay` (Java + Geyser) |
| `HEALTH_CHECK_INTERVAL` | `10` | Seconds between health checks |
| `MAX_FAILURES` | `3` | Failures before auto-failover |
| `SYNC_INTERVAL` | `3600` | Seconds between world syncs (1 hour) |
| `BACKUP_RETENTION` | `24` | Number of world backups to keep |
| `JAVA_MAX_MEM` | `4G` | Max heap for Java servers |
| `JAVA_MIN_MEM` | `2G` | Min heap for Java servers |
| `DISCOVERY_ENABLED` | `true` | Enable UDP broadcast discovery |
| `DISCOVERY_PORT` | `4711` | Discovery broadcast port |
| `DISCOVERY_SECRET` | `minecluster` | Shared secret for auth |
| `ENABLE_RCON` | `true` | Enable RCON for remote commands |
| `RCON_PASSWORD` | `changeme` | RCON password |

### servers.conf

Define servers with `SERVER_<ID>_<FIELD>` syntax:

```bash
SERVER_bedrock1_NAME="Bedrock Primary"
SERVER_bedrock1_ROLE="primary"
SERVER_bedrock1_PORT=19132
SERVER_bedrock1_TYPE="bedrock"
SERVER_bedrock1_WORLD="survival"
SERVER_bedrock1_ENABLED=true
SERVER_bedrock1_DIR="bedrock-primary"
```

Fields: `NAME`, `ROLE` (primary/backup), `HOST`, `PORT`, `TYPE` (bedrock/java), `WORLD`, `ENABLED`, `DIR`.

## Commands

```bash
# Server management
/opt/minecluster/scripts/server-manager.sh start-all
/opt/minecluster/scripts/server-manager.sh stop-all
/opt/minecluster/scripts/server-manager.sh status
/opt/minecluster/scripts/server-manager.sh start bedrock1
/opt/minecluster/scripts/server-manager.sh stop java1
/opt/minecluster/scripts/server-manager.sh restart java1

# Promote/demote
/opt/minecluster/scripts/server-manager.sh promote bedrock2
/opt/minecluster/scripts/server-manager.sh demote bedrock2

# Logs & console
/opt/minecluster/scripts/server-manager.sh logs bedrock1
/opt/minecluster/scripts/server-manager.sh console java1

# Discovery
/opt/minecluster/scripts/discovery.sh scan
/opt/minecluster/scripts/discovery.sh export

# Manual failover check
/opt/minecluster/scripts/failover.sh

# Manual world sync
/opt/minecluster/scripts/sync-worlds.sh
```

## Systemd Services

```bash
# Start everything
sudo systemctl enable --now mc-discovery mc-cluster

# Start health check timer
sudo systemctl enable --now mc-healthcheck.timer

# Start hourly sync timer
sudo systemctl enable --now mc-sync.timer

# Check status
systemctl status mc-cluster
systemctl status mc-discovery
```

## Multi-Node Setup

1. Install MineCluster on each node
2. Set the same `DISCOVERY_SECRET` in `cluster.conf` on all nodes
3. Ensure UDP port `4711` is open between nodes
4. Start `mc-discovery` on all nodes — they'll find each other automatically
5. SSH keys are generated during install; copy the public key to each node:
   ```bash
   ssh-copy-id -i /home/minecraft/.ssh/id_ed25519.pub minecraft@<other-node>
   ```

## Supported Platforms

| Distro | Status |
|---|---|
| Arch Linux | Supported |
| Ubuntu | Supported |
| Debian | Supported |
| Fedora | Supported |
| RHEL / AlmaLinux / Rocky | Supported |
| Alpine | Supported |
| openSUSE | Supported |

## License

MIT
