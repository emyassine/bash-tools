#!/usr/bin/env bash
#@name: Web Deploy
#@description: Deploy local or remote site files over SSH using rsync or relay mode.
#@meta: category=development
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "webdeploy" "$@"
