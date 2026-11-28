#!/usr/bin/env bash
#@name: Kill Port
#@description: Find and stop processes listening on a TCP/UDP port.
#@meta: category=system
#@meta: system-impact=high
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "killport" "$@"
