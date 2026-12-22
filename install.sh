#!/bin/bash
# Installs and starts the systemd service for the current user and this directory.
set -euo pipefail

[ $# -eq 1 ] || { echo "Usage: $0 TV_ADDRESS[:PORT]" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || { echo "Run as the user that owns the ADB key, not as root." >&2; exit 1; }
command -v adb >/dev/null || { echo "adb not found, install the Android platform tools first." >&2; exit 1; }

dir=$(cd "$(dirname "$0")" && pwd)
case "$dir" in *[!A-Za-z0-9/._-]*) echo "Unsupported characters in the path: $dir" >&2; exit 1 ;; esac

echo "TV=$1" | sudo tee /etc/default/yt-skip >/dev/null
sed -e "s|@USER@|$(id -un)|" -e "s|@DIR@|$dir|" "$dir/yt-skip.service.in" |
  sudo tee /etc/systemd/system/yt-skip.service >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable yt-skip
sudo systemctl restart yt-skip
echo "Installed. Follow the log with: $dir/yt-skip log"
