#!/bin/bash
# Checks what a DriveCinema node needs from the sandbox: egress, HTTP and
# BitTorrent throughput. Usage: drivecinema-probe [bittorrent-seconds]
set -uo pipefail
seconds=${1:-90}
section() { printf '\n== %s\n' "$1"; }

section Machine
echo "cpus: $(nproc)"
free -h | sed -n 2p
df -h /home/agent | tail -1

section Egress
curl -s -o /dev/null -m 10 -w 'HTTPS www.googleapis.com: HTTP %{http_code}\n' https://www.googleapis.com/drive/v3/about
if timeout 10 bash -c 'exec 3<>/dev/tcp/portquiz.net/6881; printf "GET / HTTP/1.0\r\nHost: portquiz.net\r\n\r\n" >&3; head -1 <&3' 2>/dev/null | grep -q HTTP; then
    echo "TCP portquiz.net:6881: ok"
else
    echo "TCP portquiz.net:6881: blocked"
fi
python3 - <<'EOF'
import os, socket, struct
def probe(label, address, payload):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(5)
    try:
        s.sendto(payload, address)
        s.recvfrom(2048)
        print(f'UDP {label}: ok')
    except Exception as error:
        print(f'UDP {label}: blocked ({error})')
probe('DNS 1.1.1.1:53', ('1.1.1.1', 53),
      os.urandom(2) + b'\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06google\x03com\x00\x00\x01\x00\x01')
probe('STUN 74.125.250.129:19302', ('74.125.250.129', 19302),
      struct.pack('!HHI', 1, 0, 0x2112A442) + os.urandom(12))
EOF

section "HTTP throughput (20 s)"
curl -s -o /dev/null -m 20 -w 'download: %{speed_download} B/s\n' https://ash-speed.hetzner.com/1GB.bin
head -c 100000000 /dev/urandom | curl -s -o /dev/null -m 30 -w 'upload: %{speed_upload} B/s\n' \
    --data-binary @- https://speed.cloudflare.com/__up

section "BitTorrent ($seconds s, Debian netinst ISO)"
pgrep -u "$(id -u)" -x transmission-da >/dev/null || drivecinema-transmission
set -a; . /home/agent/.config/drivecinema/rpc.env; set +a
rpc() { transmission-remote 127.0.0.1:9091 --auth "$TRANSMISSION_RPC_USER:$TRANSMISSION_RPC_PASSWORD" "$@"; }
for _ in $(seq 10); do rpc -l >/dev/null 2>&1 && break; sleep 1; done
# Debian's tracker returns a large peer list over HTTP; Ubuntu's returns very few.
source=https://cdimage.debian.org/debian-cd/current/amd64/bt-cd/
name=$(curl -s "$source" | grep -o 'debian-[0-9.]*-amd64-netinst\.iso\.torrent' | head -1)
curl -s -o /tmp/probe.torrent "$source$name"
hash=$(transmission-show /tmp/probe.torrent | awk '/Hash( v1)?:/ {print $NF; exit}')
echo "torrent: $name ($hash)"
rpc --add /tmp/probe.torrent --download-dir /home/agent/downloads/probe >/dev/null
for ((elapsed = 10; elapsed <= seconds; elapsed += 10)); do
    sleep 10
    rpc -t "$hash" -i | awk -v t="$elapsed" '
        /Percent Done:/ {done=$3} /Download Speed:/ {speed=$3" "$4} /Peers:/ {sub(/^ *Peers: /,""); peers=$0}
        END {printf "%3ds  %s  %s  %s\n", t, done, speed, peers}'
done
rpc -t "$hash" -i | grep -E 'Downloaded:|Error:' || true
rpc -t "$hash" --remove-and-delete >/dev/null
