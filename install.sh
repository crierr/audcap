#!/bin/sh
# Build a release binary and copy it onto PATH. Usage: ./install.sh [dest-dir]
set -eu
cd "$(dirname "$0")"
dest="${1:-$HOME/.local/bin}"
swift build -c release
mkdir -p "$dest"
cp .build/release/audcap "$dest/audcap"
echo "installed $dest/audcap"
