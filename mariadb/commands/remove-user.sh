#!/usr/bin/env bash
#@description: Remove a selected remote account and its grants.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/mariadb-manager.sh" "remove-remote" "$@"
