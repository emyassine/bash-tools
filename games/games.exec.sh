#!/usr/bin/env bash
#@name: Game Installers
#@description: Install supported games and related launcher files.
#@meta: category=games
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "games" "$@"
