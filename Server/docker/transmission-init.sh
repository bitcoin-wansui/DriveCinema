#!/usr/bin/with-contenv bash
# Runs inside the linuxserver/transmission container before transmission-daemon starts.
# DriveCinema reads finished files from each task's own download directory, so files
# must not sit in a separate incomplete directory.
settings=/config/settings.json
[ -f "$settings" ] || exit 0
tmp=$(mktemp)
jq '.["incomplete-dir-enabled"] = false
    | .["download-dir"] = "/downloads/drivecinema"
    | .["umask"] = 2' "$settings" > "$tmp" && cat "$tmp" > "$settings"
rm -f "$tmp"
