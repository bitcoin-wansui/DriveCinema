#!/bin/bash
# Lifecycle startup hook: runs on every sandbox boot, so it must be idempotent.
set -euo pipefail

config=/home/agent/.config/transmission-daemon
state=/home/agent/.config/drivecinema
mkdir -p "$config" "$state" /home/agent/downloads /home/agent/.local/state/drivecinema

if pgrep -u "$(id -u)" -x transmission-da >/dev/null; then
    exit 0
fi

# First boot: generate the RPC password and settings. Transmission replaces
# the plaintext password in settings.json with its hash on load.
if [ ! -f "$state/rpc.env" ]; then
    password=$(head -c 24 /dev/urandom | base64 | tr -d '/+=')
    umask 077
    printf 'TRANSMISSION_RPC_URL=http://127.0.0.1:9091/transmission/rpc\nTRANSMISSION_RPC_USER=drivecinema\nTRANSMISSION_RPC_PASSWORD=%s\n' \
        "$password" > "$state/rpc.env"
    cat > "$config/settings.json" <<EOF
{
  "rpc-bind-address": "127.0.0.1",
  "rpc-port": 9091,
  "rpc-authentication-required": true,
  "rpc-username": "drivecinema",
  "rpc-password": "$password",
  "rpc-whitelist-enabled": true,
  "rpc-whitelist": "127.0.0.1",
  "rpc-host-whitelist-enabled": true,
  "rpc-host-whitelist": "localhost,127.0.0.1",
  "download-dir": "/home/agent/downloads",
  "incomplete-dir-enabled": false,
  "dht-enabled": true,
  "pex-enabled": true,
  "lpd-enabled": false,
  "utp-enabled": true,
  "port-forwarding-enabled": false,
  "peer-limit-global": 400,
  "peer-limit-per-torrent": 100,
  "umask": 7
}
EOF
fi

exec transmission-daemon --config-dir "$config" \
    --logfile /home/agent/.local/state/drivecinema/transmission.log
