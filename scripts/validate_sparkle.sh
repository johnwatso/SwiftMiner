#!/usr/bin/env bash
# Authenticate the published ZIP and inspect the local Release app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SWIFTMINER_CONFIGURATION="${SPARKLE_VALIDATION_CONFIGURATION:-Release}"
export SWIFTMINER_SKIP_BUILD=0
export SWIFTMINER_VERIFY_DOWNLOAD=1
exec "$SCRIPT_DIR/preflight_release.sh"
