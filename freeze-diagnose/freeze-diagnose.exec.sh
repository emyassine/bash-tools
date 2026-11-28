#!/usr/bin/env bash
#@name: Freeze Diagnostics
#@description: Collect previous-boot journal messages related to graphics freezes.
#@meta: category=system
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "freeze-diagnose" "$@"
