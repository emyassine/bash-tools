#!/usr/bin/env bash
#@name: Memory Rescue
#@description: Monitor high-memory processes and record or terminate the selected process.
#@meta: category=system
#@meta: system-impact=high
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "rescue" "$@"
