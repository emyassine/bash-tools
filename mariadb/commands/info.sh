#!/usr/bin/env bash
#@description: Show MariaDB server variables and listening socket.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/mariadb-manager.sh" "info" "$@"
