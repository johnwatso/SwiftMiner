#!/bin/bash
# Keep test host overrides separate from distribution settings and artifacts.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-debug}
root=${SWIFTMINER_VALIDATION_DIR:-"${RUNNER_TEMP:-${TMPDIR:-/tmp}}/SwiftMiner-validation"}
mkdir -p "$root/$mode/home"
export TEST_RUNNER_CFFIXED_USER_HOME="$root/$mode/home"
build=(xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner
       -destination "platform=macOS,arch=$(uname -m)" -parallel-testing-enabled NO
       -derivedDataPath "$root/$mode/DerivedData" -disableAutomaticPackageResolution ONLY_ACTIVE_ARCH=YES)
case "$mode" in
    debug) "${build[@]}" -configuration Debug build test ;;
    release) "${build[@]}" -configuration Release build ;;
    release-tests|optimizer)
        build+=(-configuration Release ENABLE_TESTABILITY=YES DEAD_CODE_STRIPPING=NO ENABLE_HARDENED_RUNTIME=NO 'OTHER_LDFLAGS=$(inherited) -all_load')
        if [[ $mode == optimizer ]]; then
            # Command-line override applies only to this disposable build.
            build+=(SWIFTMINER_LLVM_WORKAROUND= -only-testing:SwiftMinerCoreTests/SwiftConcurrencyOptimizerTests)
        fi
        "${build[@]}" test ;;
    *) echo 'Expected debug, release, release-tests or optimizer' >&2; exit 2 ;;
esac
