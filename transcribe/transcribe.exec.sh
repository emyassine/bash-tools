#!/usr/bin/env bash
#@name: Media Transcription
#@description: Download media and create readable transcripts with faster-whisper.
#@meta: category=media
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "transcribe" "$@"
