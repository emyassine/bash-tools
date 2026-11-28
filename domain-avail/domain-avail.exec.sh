#!/usr/bin/env bash
#@name: Domain Availability
#@description: Check registration availability and produce batch reports for domain names.
#@meta: category=network
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "domain-avail" "$@"
