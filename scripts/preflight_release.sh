#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_PATH="$ROOT_DIR/SwiftMiner.xcodeproj"
SCHEME="${SWIFTMINER_SCHEME:-SwiftMiner}"
CONFIGURATION="${SWIFTMINER_CONFIGURATION:-Debug}"
PROJECT_YML="$ROOT_DIR/project.yml"
EXPECTED_SPARKLE_PUBLIC_KEY="rxaJsfCpTKtpqRubSfkJwKnztT5S8RHsdAueuT+jKck="

fail() {
    echo "error: $*" >&2
    exit 1
}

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
CURRENT_PROJECT_VERSION="$(extract_project_value CURRENT_PROJECT_VERSION)"
SPARKLE_PUBLIC_ED_KEY="$(extract_project_value SPARKLE_PUBLIC_ED_KEY)"

[[ -n "$MARKETING_VERSION" ]] || fail "MARKETING_VERSION missing from project.yml"
[[ -n "$CURRENT_PROJECT_VERSION" ]] || fail "CURRENT_PROJECT_VERSION missing from project.yml"
[[ "$SPARKLE_PUBLIC_ED_KEY" == "$EXPECTED_SPARKLE_PUBLIC_KEY" ]] || fail "SPARKLE_PUBLIC_ED_KEY does not match the expected Sparkle EdDSA public key"
python3 "$ROOT_DIR/scripts/build_release_notes.py" --check
python3 "$ROOT_DIR/scripts/build_release_notes.py"

verify=(python3 "$ROOT_DIR/scripts/verify_release.py" --development "$MARKETING_VERSION" "$CURRENT_PROJECT_VERSION")
if [[ -n "${SWIFTMINER_ENCLOSURE_FILE:-}" ]]; then
    "${verify[@]}" --archive "$SWIFTMINER_ENCLOSURE_FILE"
elif [[ "${SWIFTMINER_VERIFY_DOWNLOAD:-0}" == 1 ]]; then
    "${verify[@]}" --download
else
    "${verify[@]}"
fi

if [[ "${SWIFTMINER_SKIP_BUILD:-0}" == 1 ]]; then
    echo "Skipped Xcode build checks (SWIFTMINER_SKIP_BUILD=1)."
    exit 0
fi

build=(xcodebuild -project "$PROJECT_PATH" -scheme "$SCHEME" -configuration "$CONFIGURATION"
       -destination "generic/platform=macOS")
if [[ -n "${SWIFTMINER_DERIVED_DATA_PATH:-}" ]]; then
    build+=(-derivedDataPath "$SWIFTMINER_DERIVED_DATA_PATH")
fi
"${build[@]}" build

# Use exactly the same destination and DerivedData as the build above.
BUILT_PRODUCTS_DIR="$(
    "${build[@]}" -showBuildSettings |
    awk -F' = ' '/^[[:space:]]*BUILT_PRODUCTS_DIR = / && !seen++ {print $2}'
)"
[[ -n "$BUILT_PRODUCTS_DIR" ]] || fail "could not resolve BUILT_PRODUCTS_DIR from xcodebuild"
"${verify[@]}" --built-plist "$BUILT_PRODUCTS_DIR/SwiftMiner.app/Contents/Info.plist"

echo "$CONFIGURATION preflight passed for SwiftMiner $MARKETING_VERSION ($CURRENT_PROJECT_VERSION)."
