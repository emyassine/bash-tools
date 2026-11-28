#!/usr/bin/env bash
#@description: Print boolean availability results for supplied domain names.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/domain-avail.sh" "check" "$@"
