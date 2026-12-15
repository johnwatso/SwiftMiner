# Releasing SwiftMiner

ShipHook builds, code-signs and notarises the app, signs the Sparkle update with
EdDSA, uploads the GitHub Release and writes the feeds under `docs/`. The website
deploys separately. A push to `main` can publish website changes even when the
commit contains `[shiphook skip]`.

## Prepare a build

1. Keep the current marketing version until the maintainer chooses the next one.
   Update both targets in `project.yml` and run `xcodegen generate` when it changes.
2. Keep work in progress in `Documentation/ReleaseDrafts/<version>.html`. When
   the version changes, rename the draft and update its title, heading, version,
   canonical URL and introduction. Summarise changes since the previous release.
   Use the same HTML structure as a finished page, including the build in the
   metadata paragraph.
3. Run `./scripts/bump_build_number.sh`. It writes the local hour as
   `yyyyMMddHH` in the project, generated Xcode settings and existing draft.
   It leaves the published page and both appcasts alone. Check the date in the
   draft when preparing a release.
4. Run `./scripts/preflight_release.sh`. This checks the draft against the local
   build, checks the published notes against the stable feed, then builds Debug
   and inspects the actual app's version, build, feed URL and public key.
   `SWIFTMINER_SKIP_BUILD=1` runs only the metadata checks. Signature format
   alone cannot authenticate a ZIP.

A draft is required when the project version or build differs from stable.
`Documentation/ReleaseNotes/` contains published, curated pages. Those pages
override the matching files in ShipHook's `docs/release-notes/` archive. Generated
pages and feeds in `Website/public/` are ignored. Keep the sitemap tracked.

## Publish and promote the notes

1. Use ShipHook for an authorised release. Supply the finished draft as the
   release-note input. ShipHook copies the input to `docs/release-notes/`, so
   using that destination as input would make the copy fail.
2. After ShipHook publishes, fetch its commit and confirm the feed describes
   the intended version and build. Move the matching draft to
   `Documentation/ReleaseNotes/<version>.html`. Leave the archive copy intact.
3. Regenerate the site, check it and authenticate the published release.

   ```sh
   python3 scripts/stamp_site_version.py
   python3 scripts/build_release_notes.py
   python3 scripts/build_release_notes.py --check
   ./scripts/validate_sparkle.sh
   ```

4. Commit the promoted page, sitemap and stamped site changes together. Use
   `[shiphook skip]` for this website follow-up. Pages checks the stable page
   against the feed before upload. If the ShipHook commit landed before the
   curated page or sitemap, the previous site stays live until validation passes.
5. Check the deployed page at `https://swiftminer.app/release-notes/<version>.html`
   against the curated file. Use `gh release view` to confirm the tag, attached
   ZIP and user-facing release body for stable and any active beta. Verify the
   update from an older installed copy during release testing.

## Verify Sparkle

`validate_sparkle.sh` downloads the latest stable enclosure over HTTPS. It checks
the byte count, verifies the signature with CryptoKit and the public key, then
checks the archive's Info.plist against the released version and build. It also
builds Release locally and checks that app against the project. Both apps must
have the expected feed URL and public key. The local build can be ahead of stable.

Use `SWIFTMINER_ENCLOSURE_FILE=/path/to/archive.zip` for an existing download.
Set `SWIFTMINER_DERIVED_DATA_PATH` to isolate either local build. To check the
published archive alone after generating the site, run
`python3 scripts/verify_release.py --download`. An empty beta channel is valid.
A populated beta feed receives metadata checks only.

Stop on a missing or invalid signature. Report the failure and confirm the
archive and trusted key before attempting recovery. Only re-sign on explicit
authorisation, following the recovery instructions in [AGENTS.md](../AGENTS.md).
Never advance the appcast build to match a development build.

## Fallback publisher

Use `scripts/publish_sparkle_release.sh` only for an authorised release without
ShipHook. It invokes the real publisher, which can create a GitHub Release.
Start on a clean `main` matching `origin/main`. Keep exported archives outside
the checkout or in the ignored `release-artifacts/` directory.

```sh
export SPARKLE_PRIVATE_KEY_PATH="/path/to/private_key.pem"
./scripts/publish_sparkle_release.sh <version> <path_to_app_or_zip> \
  Documentation/ReleaseDrafts/<version>.html --channel stable
```

Only the selected feed and optional copied notes are committed. A changed
branch, index or remote can stop the push after the release was uploaded.
Inspect GitHub and local output before retrying. `--skip-appcast-commit` skips
Git checks and the automatic commit and push. **It still publishes the release.**
