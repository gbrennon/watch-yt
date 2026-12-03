#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SOURCE="$SCRIPT_DIR/watch-yt.sh"
TARGET="${HOME}/.local/bin/watch-yt"

if [ ! -f "$SOURCE" ]; then
    echo "Missing script: $SOURCE" >&2
    exit 1
fi

install -D -m 755 "$SOURCE" "$TARGET"
rm -f "${HOME}/.local/bin/watch-youtube.sh" "${HOME}/bin/watch-yt" "${HOME}/bin/watch-youtube.sh"
printf 'Installed %s as a regular executable at %s\n' "$SOURCE" "$TARGET"
