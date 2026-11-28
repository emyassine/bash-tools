#!/usr/bin/env bash
#@description: Deploy using the selected profile.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/yas-webdeploy" "$@"
