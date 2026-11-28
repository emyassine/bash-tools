#!/usr/bin/env bash
#@description: Check names from a file or standard input and write a CSV report.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/domain-avail.sh" "batch" "$@"
