#!/bin/bash
# Installs and starts the systemd service for the current user and this directory.
# Downloads the latest release into bin/ unless bin/yt-skip is already there.
set -euo pipefail

[ $# -eq 1 ] || { echo "Usage: $0 TV_ADDRESS[:PORT]" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || { echo "Run as the user that owns the ADB key, not as root." >&2; exit 1; }
command -v adb >/dev/null || { echo "adb not found, install the Android platform tools first." >&2; exit 1; }

dir=$(cd "$(dirname "$0")" && pwd)
case "$dir" in *[!A-Za-z0-9/._-]*) echo "Unsupported characters in the path: $dir" >&2; exit 1 ;; esac

if [ ! -x "$dir/bin/yt-skip" ]; then
  [ "$(uname -m)" = x86_64 ] || { echo "No ready-made program for $(uname -m): build it from source, see README.md." >&2; exit 1; }
  asset=yt-skip-linux-x86_64.tar.gz
  url=https://github.com/kopebax/yt-skip/releases/latest/download
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  echo "Downloading yt-skip…"
  curl -fsSL "$url/$asset" -o "$work/$asset"
  curl -fsSL "$url/$asset.sha256" -o "$work/$asset.sha256"
  (cd "$work" && sha256sum -c --quiet "$asset.sha256") || { echo "The checksum does not match." >&2; exit 1; }
  mkdir -p "$dir/bin"
  tar -xzf "$work/$asset" -C "$dir/bin" yt-skip
fi

echo "TV=$1" | sudo tee /etc/default/yt-skip >/dev/null
sed -e "s|@USER@|$(id -un)|" -e "s|@DIR@|$dir|" "$dir/yt-skip.service.in" |
  sudo tee /etc/systemd/system/yt-skip.service >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable yt-skip
sudo systemctl restart yt-skip
echo "Installed. Follow the log with: $dir/yt-skip log"
