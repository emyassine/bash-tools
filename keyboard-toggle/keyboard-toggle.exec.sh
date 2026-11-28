#!/usr/bin/env bash
#@name: Keyboard Toggle
#@description: Disable the built-in keyboard while an external keyboard is present.
#@meta: category=system
#@meta: system-impact=high
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "keyboard-toggle" "$@"
