#!/usr/bin/env bash
#@name: Lyrics Fetcher
#@description: Find lyrics for local media and save subtitle or text files.
#@meta: category=media
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "lyrics-fetch" "$@"
