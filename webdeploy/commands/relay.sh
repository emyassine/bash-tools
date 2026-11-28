#!/usr/bin/env bash
#@description: Run the immediate remote-source relay workflow.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/yas-webdeploy" --sync-without-delai "$@"
