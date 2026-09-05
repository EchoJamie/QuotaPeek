#!/bin/bash
set -euo pipefail
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
swift test "$@"
