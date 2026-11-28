#!/usr/bin/env bash
#@name: Git Add, Commit, Push
#@description: Stage repository changes, commit them, and push the current branch.
#@meta: category=development
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../_base/bashtools.sh"
bt_dispatch "gacp" "$@"
