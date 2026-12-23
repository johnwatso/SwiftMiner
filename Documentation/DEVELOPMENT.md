# Developing SwiftMiner

SwiftMiner is a native macOS application built as an Xcode project. [XcodeGen](https://github.com/yonaskolb/XcodeGen) generates `SwiftMiner.xcodeproj` from `project.yml`; the project is not a Swift Package.

## Requirements

- macOS with Xcode 27 or later, which the app icon needs
- XcodeGen 2.46.0, the version GitHub checks the generated project with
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

### Reproducible checks

Run from the repository root. Use Xcode 27 and XcodeGen 2.46.0 to reproduce the December 2026 baseline. Node runs the synthetic dashboard and Safari fixtures.

```sh
python3 -m unittest discover -s scripts/tests
scripts/validate_xcode.sh debug
scripts/validate_xcode.sh release
scripts/validate_xcode.sh release-tests
```

See the [remediation register](TechnicalDebtRemediation.md) for the baseline, fixture results and remaining manual checks. The standalone SwiftMinerServiceTool links AsyncAlgorithms explicitly because its static Core library uses asynchronous timers. CI links the tool without starting a service.

The validation workflow checks regeneration on a clean checkout. The scripts use separate Derived Data and test homes under `SWIFTMINER_VALIDATION_DIR` or a temporary directory. Debug and Release XCTest use the existing hosted target with `NetworkGuardBootstrap`. Never set `SWIFTMINER_LIVE_TWITCH` in CI. Do not run fixtures against a real account.

Release XCTest requires testability, retained symbols and an ad hoc host without hardened runtime. Loading all static library objects for that test build also makes optimized-away references such as the routing script available to the test bundle. Keep these overrides out of distribution builds.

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

Run `scripts/validate_xcode.sh optimizer` separately on toolchain changes. The scheduled and manual job clears only `SWIFTMINER_LLVM_WORKAROUND`, leaving dependency flags intact. This diagnostic intentionally fails on affected compilers. Xcode 27.0 (27A266a) returned zero for all four task keys in the December 2026 probe.

## Project Layout

```text
Sources/
  SwiftMiner/          macOS app, SwiftUI views, settings, and resources
  SwiftMinerCore/      mining engine, Twitch services, models, and persistence
  SwiftMinerService/   Discord integration and embedded Web UI server
  SwiftMinerSafariExtension/  Safari native handler and browser resources
Tests/                 Xcode unit and integration tests
Tools/
  SparklePublisher/    release packaging and Sparkle publishing tool
Website/               public website source and generated assets
docs/                  ShipHook feeds and release-note input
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
