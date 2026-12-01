#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT_DIR/lib/common.sh"

require_install

if ! is_enabled; then
  echo "mac-display is already disabled"
  exit 0
fi

launchctl bootout "gui/$UID" "$PLIST_PATH"
"$INSTALLED_BINARY" --restore --once

echo "Disabled $LABEL"
