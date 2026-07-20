commands:
server-manager.sh discover 	Broadcast once + wait for responses
server-manager.sh nodes 	Show discovered LAN nodes
server-manager.sh import-nodes 	Auto-add discovered servers to servers.conf
status 	Now also shows discovered nodes

setup:
sudo ./install.sh
sudo vim /opt/minecluster/config/servers.conf   # Configure your servers
sudo systemctl enable --now mc-cluster

extra's:
Failover - Health check runs every 10s. After 3 consecutive failures, the primary is demoted to backup and the first matching backup is promoted to primary (same port, same world). The demoted server becomes a backup when it recovers.

World sync - Every hour via systemd timer, worlds sync primary -> shared storage -> all backups via rsync. Old backups are rotated (24 kept).

Crossplay - When SERVER_TYPE="crossplay", it installs Paper + Geyser + Floodgate so Bedrock clients can connect to the Java server on the same port. 


    Every node broadcasts {"protocol":"minecluster","secret":"minecluster","node_id":"host1",...} via UDP to port 4711
    Other nodes receive it, validate the secret, store the node in discovered-nodes.json
    import-nodes writes those remote servers into servers.conf with the correct IPs
    SSH keys from install.sh enable rsync for cross-node world sync

Systemd: mc-discovery.service starts before mc-cluster with CAP_NET_RAW/CAP_NET_BROADCAST capabilities.
