#!/usr/bin/env bash
#@name: Subtitle Timing Shift
#@description: Shift SRT cue timings with backups and undo support.
#@meta: category=media
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "srt-shift" "$@"
