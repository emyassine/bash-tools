#!/usr/bin/env bash
#@description: Diagnose whether MariaDB accepts remote connections.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/mariadb-manager.sh" "diagnose" "$@"
