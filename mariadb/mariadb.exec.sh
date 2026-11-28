#!/usr/bin/env bash
#@name: MariaDB Manager
#@description: Inspect MariaDB and manage database-scoped remote access.
#@meta: category=database
#@meta: system-impact=high
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "mariadb" "$@"
