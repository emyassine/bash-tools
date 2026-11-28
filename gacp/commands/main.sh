#!/usr/bin/env bash
#@description: Stage, commit, and push the current Git repository.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/yas-gacp" "$@"
