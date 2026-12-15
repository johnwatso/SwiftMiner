# Developing SwiftMiner

SwiftMiner is a native macOS application built as an Xcode project. [XcodeGen](https://github.com/yonaskolb/XcodeGen) generates `SwiftMiner.xcodeproj` from `project.yml`; the project is not a Swift Package.

## Requirements

- macOS with Xcode
- XcodeGen
- macOS 14.0 or later as the deployment target

Xcode resolves the project's Sparkle and Swift Async Algorithms dependencies when the generated project is opened or built.

## Generate the Project

Run XcodeGen after changing `project.yml`:

```sh
xcodegen
```

Keep `project.yml` and the generated `SwiftMiner.xcodeproj` aligned. Avoid unrelated generated-project drift.

## Build and Test

`scripts/build_swiftminer.sh` builds the current checkout, including local edits.
It defaults to the SwiftMiner scheme and Release configuration. CI should check
out the intended revision in a disposable workspace before running it. To test
checkout preservation, run `python3 -m unittest scripts.tests.test_build_swiftminer`.

Build the Debug configuration with Xcode's build system:

```sh
xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner -configuration Debug build
```

Run the existing Xcode test target with:

```sh
xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner -configuration Debug test
```

### Release tests

Run the hosted suite on an Apple silicon Mac from the project root. Use a dedicated
Derived Data directory so test bundles stay separate from the app you distribute.

```sh
xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner -configuration Release \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/SwiftMiner-ReleaseTests" \
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES DEAD_CODE_STRIPPING=NO \
  ENABLE_HARDENED_RUNTIME=NO test
```

Hosted tests keep dashboard passwords in memory. The Settings reset path clears
the default dashboard user, so test reads, writes and deletes must all use that
same isolated store. Keychain integration tests use per-test service names.

The hosted tests import internal APIs from the app and its static libraries.
Keep testability enabled and preserve the symbols used only by the test bundle
for this invocation. The local ad hoc test host and Sparkle use different signing
identities, so the test command turns off hardened runtime for this isolated build.
Keep all three overrides out of the distribution build. Build the standalone Release
app with the normal project settings.
The live Twitch check remains opt-in.

### Swift 6.3/6.4 release compiler workaround

The app, core, service and test targets keep Swift's `-O` SIL optimization but disable LLVM
optimization in Release with `-Xfrontend -disable-llvm-optzns`. Swift 6.3/6.4's LLVM
dead-store elimination can remove live stores from async task-group child results;
Debug tests alone do not catch this. See [Swift issue #94708](https://github.com/swiftlang/swift/issues/94708).

`SwiftConcurrencyOptimizerTests` checks that throwing task-group children preserve
their keys and payloads. Run it with optimized Swift and the workaround enabled when
validating a compiler upgrade. Remove the flag only after that test and repeated
signed Release launches on a multi-account installation pass with the new toolchain.
LLVM optimization being disabled can increase binary size and CPU cost; retain the
workaround until the compiler upgrade is verified.

## Project Layout

```text
Sources/
  SwiftMiner/          macOS app, SwiftUI views, settings, and resources
  SwiftMinerCore/      mining engine, Twitch services, models, and persistence
  SwiftMinerService/   Discord integration and embedded Web UI server
Tests/                 Xcode unit and integration tests
Tools/
  SparklePublisher/    release packaging and Sparkle publishing tool
Website/               public website source and generated assets
Documentation/         architecture, implementation notes, and release material
SwiftMiner.icon/       source assets for the macOS application icon
SwiftMiner.xcodeproj/  generated Xcode project
project.yml            XcodeGen source configuration
scripts/               build, validation, and release automation
```

## Further Reading

- [Architecture Overview](ARCHITECTURE.md)
- [Engine Architecture](EngineArchitecture.md)
- [Release Process](RELEASING.md)
