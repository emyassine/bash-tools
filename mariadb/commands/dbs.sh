#!/usr/bin/env bash
#@description: List databases with table counts and approximate sizes.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/mariadb-manager.sh" "databases" "$@"
