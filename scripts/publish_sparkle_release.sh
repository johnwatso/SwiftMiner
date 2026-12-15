#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  scripts/publish_sparkle_release.sh <version> <exported-app-or-zip> [release-notes-html] [--channel stable|beta]
  scripts/publish_sparkle_release.sh --version <version> --artifact <path> [--release-notes <path>] [--channel stable|beta]

ShipHook-compatible options accepted:
  --app-name <value>             Accepted for compatibility (handled by publisher defaults)
  --repo-owner <value>           Accepted for compatibility (publisher derives from git remote)
  --repo-name <value>            Accepted for compatibility (publisher derives from git remote)
  --docs-dir <path>              Accepted for compatibility
  --releases-dir <path>          Accepted for compatibility
  --tag-prefix <value>           Accepted for compatibility
  --release-title <value>        Accepted for compatibility
  --download-url-base <url>      Accepted for compatibility
  --pages-base-url <url>         Accepted for compatibility
  --working-dir <path>           Overrides repository root used by SparklePublisher
  --skip-appcast-commit          Skip Git checks, commit and push (still publishes the release)
USAGE
}

VERSION=""
ARTIFACT_PATH=""
RELEASE_NOTES_PATH=""
CHANNEL="${SHIPHOOK_RELEASE_CHANNEL:-stable}"
WORKING_DIR=""
SKIP_APPCAST_COMMIT=0

if [[ $# -ge 2 && "$1" != --* ]]; then
  VERSION="$1"
  ARTIFACT_PATH="$2"
  shift 2
  if [[ $# -gt 0 && "$1" != --* ]]; then
    RELEASE_NOTES_PATH="$1"
    shift
  fi
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="${2:-}"
      shift 2
      ;;
    --artifact)
      ARTIFACT_PATH="${2:-}"
      shift 2
      ;;
    --release-notes)
      RELEASE_NOTES_PATH="${2:-}"
      shift 2
      ;;
    --channel)
      CHANNEL="${2:-}"
      shift 2
      ;;
    --working-dir)
      WORKING_DIR="${2:-}"
      shift 2
      ;;
    --app-name|--repo-owner|--repo-name|--docs-dir|--releases-dir|--tag-prefix|--release-title|--download-url-base|--pages-base-url)
      # Accepted for ShipHook compatibility; SparklePublisher derives these internally.
      shift 2
      ;;
    --skip-appcast-commit)
      SKIP_APPCAST_COMMIT=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ -z "$VERSION" || -z "$ARTIFACT_PATH" ]]; then
  usage
  exit 1
fi

if [[ "$CHANNEL" != "stable" && "$CHANNEL" != "beta" ]]; then
  echo "Unsupported channel: $CHANNEL" >&2
  exit 1
fi

if [[ -n "$WORKING_DIR" ]]; then
  ROOT_DIR="$(cd "$WORKING_DIR" && pwd)"
else
  ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

DERIVED_DATA_DIR="${SPARKLE_PUBLISHER_DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/SwiftMiner-SparklePublisher}"
PROJECT_PATH="$ROOT_DIR/SwiftMiner.xcodeproj"
CONFIGURATION="${SPARKLE_PUBLISHER_CONFIGURATION:-Release}"
PUBLISHER_BINARY="$DERIVED_DATA_DIR/Build/Products/$CONFIGURATION/SparklePublisher"

fail() {
  echo "error: $*" >&2
  exit 1
}

repo_git() {
  git -C "$ROOT_DIR" "$@"
}

[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)+([-+][a-zA-Z0-9.-]+)?$ ]] || fail "Invalid release version: $VERSION"
branch_ref=refs/heads/main
check_publish_base() {
  [[ "$(repo_git symbolic-ref -q HEAD)" == "$branch_ref" ]] || fail "Publish from main."
  [[ "$(repo_git rev-parse HEAD)" == "$base" ]] || fail "HEAD changed during publication."
  local remote
  remote="$(repo_git ls-remote --exit-code origin "$branch_ref")" || fail "Cannot resolve origin/main."
  [[ "$remote" == "$base"$'\t'"$branch_ref" ]] || fail "Local main must match origin/main before publishing."
}

check_clean_checkout() {
  local status
  status="$(repo_git status --porcelain --untracked-files=normal)"
  [[ -z "$status" ]] || fail "Publish from a clean checkout. Move release artifacts outside the working tree."
  check_publish_base
}

if [[ "$SKIP_APPCAST_COMMIT" -eq 0 ]]; then
  base="$(repo_git rev-parse --verify HEAD)"
  check_clean_checkout
fi

xcodebuild \
  -project "$PROJECT_PATH" \
  -scheme SparklePublisher \
  -configuration "$CONFIGURATION" \
  -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED_DATA_DIR" \
  build

PUBLISHER_ARGS=(--version "$VERSION" --artifact "$ARTIFACT_PATH" --channel "$CHANNEL")
if [[ -n "$RELEASE_NOTES_PATH" ]]; then
  PUBLISHER_ARGS+=(--release-notes "$RELEASE_NOTES_PATH")
fi

if [[ "$SKIP_APPCAST_COMMIT" -eq 0 ]]; then
  check_clean_checkout
fi
env SWIFTMINER_ROOT="$ROOT_DIR" "$PUBLISHER_BINARY" "${PUBLISHER_ARGS[@]}"

if [[ "$SKIP_APPCAST_COMMIT" -eq 1 ]]; then
  echo "Skipping appcast git commit/push by request."
  exit 0
fi

files=(docs/appcast.xml)
prefix=""
if [[ "$CHANNEL" == beta ]]; then
  files=(docs/beta/appcast.xml)
  prefix="beta "
fi
if [[ -n "$RELEASE_NOTES_PATH" ]]; then
  files+=("docs/release-notes/$VERSION.html")
fi

# Publication can take several minutes. Refuse to mix in work staged since it began.
check_publish_base
repo_git diff --cached --quiet || fail "Index changed during publication. Review changes before committing."
repo_git add -- "${files[@]}"
if repo_git diff --cached --quiet -- "${files[@]}"; then
  echo "No appcast documentation changes to commit."
  exit 0
fi

repo_git commit --only -m "chore(shiphook): update ${prefix}appcast for SwiftMiner $VERSION [shiphook skip]" -- "${files[@]}"
commit="$(repo_git rev-parse HEAD)"
[[ "$(repo_git rev-parse "$commit^")" == "$base" ]] || fail "Unexpected parent of appcast commit."
repo_git push origin "$commit:$branch_ref"
