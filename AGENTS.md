# SwiftMiner Agent Notes

If you suggest Swift Package Manager, your solution is incorrect.

## Project Constraints

- This is an Xcode macOS app project, not a Swift Package.
- Do not convert any part of the project to SwiftPM.
- Do not introduce `Package.swift`.
- Do not use `swift build`, `swift test`, or SwiftPM tooling.
- Do not restructure files into a package layout.

## Build System

SwiftMiner is **not** a Swift Package. There is no `Package.swift`. Do not run `swift build` or `swift test` — they will not find this project.

The Xcode project is generated from `project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen). Build and test with `xcodebuild`:

```sh
xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner -configuration Debug build
xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner -configuration Debug test
```

Use the Xcode build system only:

```sh
xcodebuild -scheme SwiftMiner -project SwiftMiner.xcodeproj
```

Maintain the existing project structure and targets. Any tests must integrate with the existing Xcode test target.

Run `xcodegen` after editing `project.yml` to regenerate `SwiftMiner.xcodeproj`.

After `xcodegen` runs, SourceKit may briefly surface stale diagnostics — most often `No such module 'SwiftMinerCore'` in app-target files, or `No such module 'XCTest'` in new test files. These are editor-only and clear once `xcodebuild` has produced fresh module artifacts. Trust `xcodebuild build` / `xcodebuild test` results over SourceKit warnings.

## ShipHook Developer and API

Use the installed ShipHook Developer CLI for local agent communication with the build Mac. Start with the [API and automation guide](https://shiphook.maxhewett.com/wiki/api/), the [full API reference](https://github.com/maxhewett/ShipHook/blob/main/API.md), and the [CLI documentation](https://github.com/maxhewett/ShipHook#use-shiphook-developer-from-an-agent) for current commands and capabilities.

In ShipHook Developer, select SwiftMiner → Server Status → **Copy Agent Status Command** to obtain the current executable path and project ID. This also works when macOS runs the app from an App Translocation path; do not persist that temporary path in scripts. For a normal installation:

```sh
developer="/Applications/ShipHook Developer.app/Contents/MacOS/ShipHook Developer"
"$developer" --cli projects
"$developer" --cli status PROJECT_ID
"$developer" --cli git-status PROJECT_ID
"$developer" --cli jobs PROJECT_ID
"$developer" --cli log PROJECT_ID JOB_ID
"$developer" --cli download PROJECT_ID JOB_ID ./preview.zip
```

- Discover the project ID and verify its identity and capabilities; do not assume connection IDs are portable between Macs or checkouts.
- The CLI emits JSON and uses the opted-in project's saved connection with credentials kept in Keychain. Prefer this over extracting credentials or creating another token. If a request waits on Keychain access, let the user handle any macOS credential prompt.
- **Allow local agent access** must be enabled. Git writes, working-copy/archive uploads, and publishing have separate project permissions. Respect the current permissions and the user's task scope; a reported server capability alone does not authorize an action.
- For an authorized private preview build, use `"$developer" --cli build PROJECT_ID preview ALLOWED_BRANCH FULL_COMMIT_SHA`. The commit must be reachable from an allowed branch. Poll jobs to a terminal state, inspect logs, and download the private ZIP when requested. Preview/test jobs are separate from beta/stable publication.
- For direct HTTP integrations, use the server's `/api` interactive reference and scoped bearer tokens over HTTPS outside loopback. Keep tokens in a secret store, never in repository files or logs.
- `GET /api/v1/developer/project`, `/api/v1/developer/status`, `/api/v1/developer/releases`, and `/api/v1/developer/jobs` provide project, server, release, and job information. `POST /api/v1/developer/check` checks the configured branch **without building or publishing**; poll developer status for the result.
- The general `POST /api/v1/check` endpoint (and its `/build` alias) can build **and publish** according to repository settings. Do not use it as a read-only connectivity or status check.
- Developer jobs accept `repositoryID`, `branch`, the full commit SHA as `commit`, and `action` (`preview`, `test`, `beta`, or `stable`). Beta/stable actions publish releases and require release authority. Poll until `completed`, `skipped`, `failed`, or `cancelled`; matching queued/running requests return the existing job.
- Treat `feedUpdates` as hints: verify the announced commit against Git before updating a checkout. Preserve the appcast, Sparkle, versioning, and curated release-note requirements below when performing release work.

## Scope Discipline

- Keep changes scoped to the user-requested feature or fix.
- When the requested work is in the Discord / Integrations UI, modify only the related SwiftUI views and directly supporting tests unless the user explicitly asks otherwise.
- Do not refactor unrelated architecture.
- Do not introduce new modules or packages.

Agents should still locate the relevant view and tests when needed. The constraint is the environment: keep the solution inside the existing Xcode project structure and target layout.

## Icons

Only use icons from an established icon set. Never hand-draw, trace, or invent SVG paths, and never use text glyphs (`×`, `→`, `✓`) in place of an icon.

- **Web dashboard:** [Lucide](https://lucide.dev), pinned to `lucide-static@0.460.0` (ISC). Copy the icon's elements from `package/icons/<name>.svg` unmodified. Stripping `class`, `width` and `height`, and setting `stroke-width` to match neighbouring icons, is fine; editing path data is not. Do not mix in paths from a different Lucide version.
- **Native app:** SF Symbols via `Image(systemName:)`.
- **Brand marks** (Twitch, Discord, the SwiftMiner logo) are the exception: use the official artwork already in the project.
- If no icon in the set fits, ask instead of drawing one.

## Versioning

`MARKETING_VERSION` is manually owned by the user. Do not invent or bump it unless the user explicitly asks. If a change looks like it should ship under a new marketing version, suggest the bump and explain why instead of making it silently.

`CURRENT_PROJECT_VERSION` is timestamp-based and should be updated whenever making or preparing code, project, appcast, or release-note changes.

Follow release-versioning best practices. If the agent believes a build or version bump is appropriate, call that out clearly in the plan or final notes, including which value should change and why. Do not surprise the user with a marketing-version change.

Use the local project time at the moment of the change, formatted as:

```text
yyyyMMddHH
```

Example: `2026050109` means 2026 May 1 at 9am.

When updating the build number:

- Read the active marketing version from `project.yml`.
- Generate the new build number from the current local time.
- Update `CURRENT_PROJECT_VERSION` in `project.yml`.
- Update matching `CURRENT_PROJECT_VERSION` entries in `SwiftMiner.xcodeproj/project.pbxproj`.
- **Do not touch `docs/appcast.xml` (or `docs/beta/appcast.xml`).** ShipHook owns these — see warning below. The `Website/public/appcast.xml` / `Website/public/beta/appcast.xml` copies are build output generated from `docs/` by `.github/workflows/deploy-website.yml` at deploy; they are `.gitignore`d and must not be committed.

> [!WARNING]
> **Agents must not update `docs/appcast.xml` / `docs/beta/appcast.xml`.** ShipHook writes to `docs/` (its only known write location), and the deploy workflow copies those files into `Website/public/` when publishing. The appcast advertises updates to every installed copy of the app, and its `sparkle:version` must always match the `CFBundleVersion` of the exact binary at the `<enclosure url>`. If an agent bumps `sparkle:version` on an ordinary dev commit while the enclosure still points at the previously released zip, Sparkle sees a "newer" build, prompts an update, downloads the *same old* binary, and nags users in an endless loop.
>
> `CURRENT_PROJECT_VERSION` in `project.yml` / `project.pbxproj` may be bumped freely on dev commits — but leave the appcast to ShipHook. ShipHook signs the appcast itself. The **only** time the appcast is edited by hand is a fallback re-signing the user explicitly asks for (see "Appcast EdDSA signing" below), and even then you only insert the `sparkle:edSignature` for the binary ShipHook already published — never the version/build fields.

- Keep unreleased notes at `Documentation/ReleaseDrafts/<MARKETING_VERSION>.html`.
  Create the draft when development resumes after a release. Keep its build in
  sync with the project using `./scripts/bump_build_number.sh`. If the marketing
  version changes, rename the draft and update its metadata and links.
- Preserve the shipped page at `Documentation/ReleaseNotes/<version>.html` until
  ShipHook publishes the corresponding new build. Website deployment on main
  runs independently of ShipHook.
- Run `python3 scripts/build_release_notes.py` and its `--check` mode, then
  `python3 scripts/verify_release.py` to check the generated stable page against
  the published feed. See [RELEASING.md](Documentation/RELEASING.md).

### Engine versioning

`MinerEngineVersion` in `Sources/SwiftMinerCore/Engine/MinerEngineVersion.swift` stamps the mining engine itself. Unlike `MARKETING_VERSION`, it is **agent-owned**: bump it as part of the change, without asking the user first.

Bump it whenever a change to `Sources/SwiftMinerCore/Engine/` alters mining behaviour — scheduling, channel selection, drop progress, claiming, campaign handling, the watch loop, worker lifecycle, or the operational events those emit. Comment-only edits, log-string rewording, and formatting do not count.

- **Minor** (`4.14` → `4.15`) for an ordinary engine change. This is nearly always the right bump; one per change that lands, not one per file touched.
- **Major** (`4.x` → `5.0`) only for a structural era: a new decomposition of the engine files, or a rewrite of how workers are supervised or driven. Call a major bump out explicitly in the final notes.
- Always set `updated` to the current local date (`yyyy-MM-dd`) in the same edit, and add the era to the doc comment's history list when bumping the major.
- **Add an entry at the top of `Documentation/EngineChangelog.md` in the same edit** — `- **<version>** · <date> · \`<short hash>\` — <what changed and why>`. The hash is only known after committing, so write the entry with the rest of the change and fill the hash in immediately after (`git commit --amend` is fine). One entry per version; a version with no entry defeats the point of the number.

Describe the change the way a release note would: what behaviour moved and what it fixes, not which functions were touched. The changelog is the answer to "what is in the engine I'm running", so an entry that only says "refactor" is not worth writing.

The version is read by the engine start log line, the diagnostic report header, the About panel, Settings → Mining, and the web dashboard footer. Nothing else needs updating when it moves.

### Curated release notes and GitHub Releases

The polished, curated release notes are authoritative. ShipHook may create a generic
page from the tip commit message as part of publishing; that output is a transport
fallback, not acceptable final release copy.

- Use [SwiftMiner 1.46.6](Documentation/ReleaseNotes/1.46.6.html) as the HTML
  template. Preserve its light and dark styles, typography, spacing, purple
  section borders and “All release notes” footer. Update the page title,
  description, canonical URL, `<h1>` and version, build and date line.
- Start the `<p class="intro">` summary with `SwiftMiner <version>` and describe
  the main improvements in one short sentence.
- When the release includes fixes, put `<h2>🐝 Bug fixes</h2>` first. Omit empty
  sections. Give each other section a short Title Case heading with one leading
  emoji, such as `<h2>🎁 Drops and Campaign Progress</h2>`. The release index
  uses the first heading’s emoji.
- Use one `<section>` per topic with an `<h2>` followed by a plain `<ul>` of
  concise, user-facing `<li>` entries. Avoid inline bold labels and emphasis.
  Keep the same heading order, emoji and plain bullets in the GitHub Release.
- Compare the rendered draft with the published example before handing it to
  ShipHook. The release-note checker does not verify visual consistency.
- A finished release note should be easy to scan while retaining useful detail:
  group related changes into a small number of outcome-focused sections, lead with
  what improved for the user, and combine closely related implementation details.
  Do not publish a commit dump, a single refactor description, or internal class and
  function names as the primary release story.
- Treat a page as generic ShipHook output when it lacks the normal SwiftMiner version
  title, introduction, and structured sections, or when it mostly repeats the latest
  commit message. `python3 scripts/build_release_notes.py --check` detects this shape.
- Give ShipHook the finished draft as input. Never author a page in
  `docs/release-notes/`, which is ShipHook's copy destination. After the feed
  confirms the matching build, promote the draft to
  `Documentation/ReleaseNotes/<version>.html`, regenerate the site and commit
  any sitemap and static version updates.
- After every ShipHook release, run the release-note builder and verify that the
  generated website page for that version exactly matches the curated input. If
  ShipHook committed a generic page under `docs/`, leave the curated input in place;
  it remains the public authority and safely shadows the generated page.
- The matching GitHub Release body should follow the same editorial style and cover
  the same user-visible changes, using concise Markdown headings and bullets. It does
  not need to reproduce every sentence, but it must not be only a commit title or raw
  implementation notes.
- For every stable and beta release, review the included pull requests and commits
  to identify contributors and verify their GitHub usernames. Thank each contributor
  in the relevant release-note bullet and link their PR when applicable.
- In the GitHub Release body, use a plain `@username` mention for each contributor.
  Markdown profile links and inline code prevent GitHub from recognising the mention.
  In the website HTML, link the same username to the contributor’s GitHub profile.
  Follow the [SwiftMiner 1.47.1 release](https://github.com/johnwatso/SwiftMiner/releases/tag/v1.47.1)
  for an example.
- After publishing or editing the release, open the public GitHub Release page and
  verify that each credited contributor appears in GitHub’s **Contributors** section.
  If someone is missing, check the handle and mention formatting. With publishing
  authority, correct the body using `gh release edit` and recheck the page.
  Report any unresolved omissions.
- As part of every release completion, and during periodic release-maintenance audits,
  inspect at least the latest stable GitHub Release (and latest beta when applicable)
  with `gh release view`. Confirm its version, body, tag, and attached SwiftMiner zip.
  If the body is generic and the task includes release publishing authority, replace
  it with a Markdown rendering of the curated notes using `gh release edit`; otherwise
  report the mismatch explicitly for the user to approve. Also verify that its linked
  website notes resolve to the curated page.

Before reporting that version/build changes are complete, verify the built app Info.plist reports the expected values:

```sh
xcodebuild -project SwiftMiner.xcodeproj -scheme SwiftMiner -configuration Debug build
/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' ~/Library/Developer/Xcode/DerivedData/SwiftMiner-*/Build/Products/Debug/SwiftMiner.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' ~/Library/Developer/Xcode/DerivedData/SwiftMiner-*/Build/Products/Debug/SwiftMiner.app/Contents/Info.plist
```

Also verify Sparkle config is still present in the built app Info.plist:

```sh
/usr/libexec/PlistBuddy -c 'Print SUFeedURL' ~/Library/Developer/Xcode/DerivedData/SwiftMiner-*/Build/Products/Debug/SwiftMiner.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' ~/Library/Developer/Xcode/DerivedData/SwiftMiner-*/Build/Products/Debug/SwiftMiner.app/Contents/Info.plist
```

## Sparkle Integrity

Do not break Sparkle updates. Treat Sparkle configuration as release-critical whenever touching project settings, Info.plist generation, appcast files, release notes, signing/notarization settings, or build/version metadata.

The Sparkle public ED key is especially fragile and must not be lost. Preserve `SUPublicEDKey` in `project.yml`, `SwiftMiner.xcodeproj/project.pbxproj`, and the built app Info.plist whenever project files are regenerated or build settings are touched. If `SUPublicEDKey` is missing from the built app, the work is not complete and must not be committed.

Before reporting related work complete, verify:

- `SUFeedURL` is present in the built app Info.plist.
- `SUPublicEDKey` is present in the built app Info.plist.
- `docs/appcast.xml` uses the active `MARKETING_VERSION` as `sparkle:shortVersionString`.
- `docs/appcast.xml`'s `sparkle:version` matches the `CFBundleVersion` of the released binary at the `<enclosure url>` — **not** simply the current working-tree `CURRENT_PROJECT_VERSION` (these differ on any commit made after the last release).
- Release-note links in `docs/appcast.xml` point to existing files.

Before committing changes that touch Sparkle, appcast, release notes, build settings, Info.plist generation, signing/notarization settings, or version metadata, test that Sparkle update configuration still works in the built app. At minimum, build the app and verify the Sparkle Info.plist keys and appcast metadata above before committing.

### Appcast EdDSA signing

Releases are produced by ShipHook, which code-signs, notarizes **and EdDSA-signs** the update: ShipHook-pushed appcast commits (authored by Max Hewett, message prefix `chore(shiphook): update appcast for SwiftMiner ...`) include `sparkle:edSignature` on the `<enclosure>`. Do not re-sign a ShipHook release, and do not suggest re-signing as a routine post-release step. (Releases up to 1.45.x shipped without the signature and were re-signed by hand; that is no longer needed.)

After a ShipHook release, run `./scripts/validate_sparkle.sh` to build Release and verify the published stable archive. For a manual verification or a beta release, follow these steps.

1. Download the released zip from the GitHub Release matching the appcast `enclosure url` and confirm its size equals the enclosure `length`.
2. Verify the appcast `sparkle:edSignature` against the zip using the public key (`SPARKLE_PUBLIC_ED_KEY` in `project.yml`). This needs no keychain access, so prefer it to `sign_update --verify`, which reads the private key from the keychain. A CryptoKit one-off works:

   ```swift
   // swift verify.swift <publicKeyBase64> <signatureBase64> <zip>
   import CryptoKit; import Foundation
   let a = CommandLine.arguments
   let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: a[1])!)
   print(key.isValidSignature(Data(base64Encoded: a[2])!, for: try Data(contentsOf: URL(fileURLWithPath: a[3]))) ? "VALID" : "INVALID")
   ```

3. Check the zip's app reports the released `CFBundleShortVersionString` / `CFBundleVersion` and still contains `SUFeedURL` and `SUPublicEDKey`.

If the signature is missing or does not verify, report it to the user — installed copies will reject the update — and only re-sign by hand if they ask:

1. Run Sparkle's `sign_update <zip>`. The binary is at `~/Library/Developer/Xcode/DerivedData/SwiftMiner-*/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update` after any build. Approve the keychain access prompt.
2. Set the returned `sparkle:edSignature="…"` on the `<enclosure>` in `docs/appcast.xml` (and `docs/beta/appcast.xml` for beta releases). Do not edit the `Website/public` copies; the deploy workflow overwrites them.
3. Re-run the public-key verification above, then commit and push so GitHub Pages serves the signed feed.

To confirm the keychain's private key matches the embedded public key, run `<sparkle-bin>/generate_keys -p`; the printed value must equal `SPARKLE_PUBLIC_ED_KEY` in `project.yml`. If they don't match, the resulting signature will be rejected by every installed copy of the app — do not push such a "signed" appcast and treat it as a key-rotation incident instead.

## Project Generation

`project.yml` is the source config for generated Xcode project settings. If a package, dependency, version, build setting, or Sparkle Info.plist setting changes, keep `project.yml` and `SwiftMiner.xcodeproj/project.pbxproj` aligned.

Avoid committing unrelated XcodeGen metadata drift. In particular, do not let package/project regeneration silently roll back:

- `MARKETING_VERSION`
- `CURRENT_PROJECT_VERSION`
- Sparkle appcast/public-key Info.plist settings
- existing scheme metadata or build settings unrelated to the requested change
