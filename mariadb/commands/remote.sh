#!/usr/bin/env bash
#@description: Show remote accounts and grants tracked by this tool.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/mariadb-manager.sh" "remote" "$@"
