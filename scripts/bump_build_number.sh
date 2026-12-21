#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_YML="$ROOT_DIR/project.yml"
PBXPROJ="$ROOT_DIR/SwiftMiner.xcodeproj/project.pbxproj"

BUILD_NUMBER="${1:-$(date +%Y%m%d%H)}"

if [[ ! "$BUILD_NUMBER" =~ ^[0-9]{10}$ ]]; then
    echo "error: build number must use yyyyMMddHH, got '$BUILD_NUMBER'" >&2
    exit 1
fi

# App and extension must agree before changing either target.
extract_project_value() {
    local key="$1" values
    values="$(sed -nE "s/^[[:space:]]*$key:[[:space:]]*\"?([^\"]+)\"?[[:space:]]*$/\1/p" "$PROJECT_YML" | sort -u)"
    if [[ -z "$values" || "$values" == *$'\n'* ]]; then
        echo "error: missing or conflicting $key in project.yml" >&2
        return 1
    fi
    printf '%s\n' "$values"
}

MARKETING_VERSION="$(extract_project_value MARKETING_VERSION)"
extract_project_value CURRENT_PROJECT_VERSION >/dev/null

perl -0pi -e 's/CURRENT_PROJECT_VERSION: "\d{10}"/CURRENT_PROJECT_VERSION: "'$BUILD_NUMBER'"/g' "$PROJECT_YML"
perl -0pi -e 's/CURRENT_PROJECT_VERSION = \d{10};/CURRENT_PROJECT_VERSION = '$BUILD_NUMBER';/g' "$PBXPROJ"

DRAFT="$ROOT_DIR/Documentation/ReleaseDrafts/$MARKETING_VERSION.html"
if [[ -f "$DRAFT" ]]; then
    perl -0pi -e 's/Build \d{10}/Build '$BUILD_NUMBER'/g' "$DRAFT"
fi

python3 "$ROOT_DIR/scripts/build_release_notes.py"

echo "Updated SwiftMiner $MARKETING_VERSION build number to $BUILD_NUMBER."
