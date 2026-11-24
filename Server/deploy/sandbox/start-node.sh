#!/bin/bash
# Lifecycle startup hook: runs on every sandbox boot, so it must be idempotent.
# Starts Transmission, then the node worker when the sandbox was created with
# DRIVECINEMA_CONTROL_URL and DRIVECINEMA_NODE_TOKEN.
set -euo pipefail

drivecinema-transmission
[ -n "${DRIVECINEMA_CONTROL_URL:-}" ] && [ -n "${DRIVECINEMA_NODE_TOKEN:-}" ] || exit 0
if pgrep -u "$(id -u)" -f 'python[0-9.]* -m drivecinema.node' >/dev/null; then
    exit 0
fi

set -a
. /home/agent/.config/drivecinema/rpc.env
set +a
export DRIVECINEMA_DOWNLOAD_DIR=/home/agent/downloads
nohup setsid python -m drivecinema.node >> /home/agent/.local/state/drivecinema/node.log 2>&1 < /dev/null &
