# SwiftMiner Website

This folder contains the production website published at
[swiftminer.app](https://swiftminer.app).

## Structure

- `public/` contains the static site uploaded to GitHub Pages after generation.
- `public/appcast.xml` and `public/beta/appcast.xml` are release-critical
  generated copies of the ShipHook feeds under `docs/`.
- `public/release-notes/` contains generated release-note pages.
- `public/help/` contains the help and knowledge-base pages.
- `styles/` contains stylesheet source files that are not published directly.
- `tailwind.config.js` configures the generated Tailwind stylesheet.

## Editing

Edit the app icon in `SwiftMiner.icon` with Icon Composer. From the repository
root, run `./scripts/export_icons.sh` with Xcode 27 and `cwebp` installed to
refresh the website, Web Dashboard and Safari extension icons together.

Most pages are plain HTML, CSS, and JavaScript. After changing Tailwind classes,
rebuild the generated stylesheet from the repository root:

```sh
npx tailwindcss@3.4.19 -c Website/tailwind.config.js \
  -i Website/styles/tailwind.src.css \
  -o Website/public/assets/css/tailwind.css --minify
```

For a local preview, run these commands from the repository root.

```sh
python3 scripts/stamp_site_version.py
python3 scripts/build_release_notes.py
python3 scripts/build_release_notes.py --check
python3 scripts/verify_release.py
```

The first command updates the tracked download and landing page fallbacks.
The notes builder merges the ShipHook archive with published curated pages.
Keep unreleased work in `Documentation/ReleaseDrafts/`. ShipHook signs the
update. See the [release runbook](../Documentation/RELEASING.md) for verification.
Never edit either feed during website work.

## Deployment

`.github/workflows/deploy-website.yml` uploads `Website/public/` as the GitHub
Pages artifact whenever website files change on `main`. The contents of
`public/` become the domain root, so public URLs remain `/appcast.xml`,
`/help/`, `/download/`, and `/release-notes/`.
