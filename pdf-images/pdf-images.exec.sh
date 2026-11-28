#!/usr/bin/env bash
#@name: PDF Image Extractor
#@description: Extract images from PDFs and deduplicate the resulting PNG files.
#@meta: category=documents
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "pdf-images" "$@"
