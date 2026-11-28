#!/usr/bin/env bash
#@description: Install the Star Wars game package.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/commands/install-star-wars.sh" "$@"
