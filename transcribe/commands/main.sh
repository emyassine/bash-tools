#!/usr/bin/env bash
#@description: Transcribe one or more media URLs into a text or Markdown file.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
exec bash "$SCRIPT_DIR/yas-transcribe" "$@"
