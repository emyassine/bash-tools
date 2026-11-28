#!/usr/bin/env bash
#@description: Grant one remote account access to a selected database.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/mariadb-manager.sh" "grant" "$@"
