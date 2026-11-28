#!/usr/bin/env bash
#@name: Anti Flood
#@description: Lock repeated right-arrow presses through evtest and xmodmap.
#@meta: category=system
#@meta: system-impact=high
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "anti-flood" "$@"
