#!/usr/bin/env python3
"""Check the published feed and generated pages. Optionally authenticate the stable ZIP."""
from __future__ import annotations

import argparse
import base64
import binascii
import plistlib
import re
import subprocess
import tempfile
import zipfile
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit
from xml.etree import ElementTree

from build_release_notes import SITE_ORIGIN, ReleaseNote, archive_html, load_notes, validate
from stamp_site_version import SPARKLE_NS, StampError, validate_release_metadata

ROOT = Path(__file__).resolve().parents[1]
SPARKLE = f"{{{SPARKLE_NS}}}"
PUBLIC_KEY = "rxaJsfCpTKtpqRubSfkJwKnztT5S8RHsdAueuT+jKck="
FEED_URL = f"{SITE_ORIGIN}/appcast.xml"
LEGACY_FEED_URL = "https://johnwatso.github.io/SwiftMiner/appcast.xml"


@dataclass(frozen=True)
class Release:
    version: str
    build: str
    url: str
    length: int
    signature: str
    notes: str


def latest(path: Path, *, beta: bool = False) -> Release | None:
    channel = ElementTree.parse(path).find("./channel")
    if channel is None:
        raise ValueError(f"{path}: missing channel")
    items = channel.findall("item")
    if beta and not items:
        return None
    if not items:
        raise ValueError(f"{path}: missing stable release")
    for item in items:
        if not re.fullmatch(r"[0-9]{10}", item.findtext(SPARKLE + "version", "").strip()):
            raise ValueError(f"{path}: invalid build number")
    item = max(items, key=lambda entry: entry.findtext(SPARKLE + "version").strip())
    build = item.findtext(SPARKLE + "version").strip()
    version = item.findtext(SPARKLE + "shortVersionString", "").strip()
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)+(?:[-+][a-zA-Z0-9.-]+)?", version):
        raise ValueError(f"{path}: invalid short version")
    if len(item.findall("enclosure")) != 1:
        raise ValueError(f"{path}: expected a single enclosure for {version}")
    enclosure = item.find("enclosure")
    url = enclosure.get("url", "").strip()
    parsed = urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname or not parsed.path.endswith(".zip"):
        raise ValueError(f"{path}: invalid enclosure URL")
    if not beta:
        validate_release_metadata(version, url)
    length = enclosure.get("length", "")
    if not re.fullmatch(r"[1-9][0-9]*", length):
        raise ValueError(f"{path}: invalid enclosure length")
    signature = enclosure.get(SPARKLE + "edSignature", "")
    try:
        valid = len(base64.b64decode(signature, validate=True)) == 64
    except binascii.Error:
        valid = False
    if not valid:
        raise ValueError(f"{path}: missing or malformed sparkle:edSignature")
    notes = item.findtext(SPARKLE + "releaseNotesLink", "").strip()
    return Release(version, build, url, int(length), signature, notes)


def check_pages(root: Path, stable: Release, beta: Release | None) -> None:
    pages = root / "Website/public/release-notes"
    notes = load_notes(root / "docs/release-notes", root / "Documentation/ReleaseNotes")
    for release in (stable, beta):
        if not release or not release.notes:
            continue
        link = urlsplit(release.notes)
        origins = (SITE_ORIGIN, LEGACY_FEED_URL.rsplit("/", 1)[0])
        targets = {f"{origin}/release-notes/{release.version}.html" for origin in origins}
        target = link._replace(query="", fragment="").geturl()
        if target not in targets or not (pages / f"{release.version}.html").is_file():
            raise ValueError(f"Unresolved release notes link: {release.notes}")
    current = next((n for n in notes if n.version == stable.version), None)
    if not current or current.build != stable.build:
        raise ValueError(f"Expected published {stable.version}.html to describe Build {stable.build}")
    expected = (archive_html(current).encode() if current.path.parent == root / "docs/release-notes"
                else current.path.read_bytes())
    if (pages / current.filename).read_bytes() != expected:
        raise ValueError(f"Generated {current.filename} differs from the published input")
    if current.filename not in (pages / "index.html").read_text(encoding="utf-8"):
        raise ValueError(f"Missing {current.filename} in release notes index")
    for note in notes:
        if note.sort_key > current.sort_key and not (beta and note.version == beta.version):
            raise ValueError(f"Unreleased {note.filename} belongs in Documentation/ReleaseDrafts")


def check_draft(root: Path, release: Release, version: str, build: str) -> None:
    if (version, build) == (release.version, release.build):
        return
    draft = ReleaseNote(root / "Documentation/ReleaseDrafts" / f"{version}.html")
    problems = validate([draft])
    if problems:
        raise ValueError("\n".join(problems))
    if draft.build != build:
        raise ValueError(f"Expected Build {build} in {draft.path}")


def check_plist(info: dict, version: str, build: str, *, feed_url: str = FEED_URL) -> None:
    expected = {"CFBundleShortVersionString": version, "CFBundleVersion": build,
                "SUFeedURL": feed_url, "SUPublicEDKey": PUBLIC_KEY}
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError(f"Info.plist: expected {key} = {value}, got {info.get(key)!r}")


def verify_archive(release: Release, path: Path) -> None:
    if path.stat().st_size != release.length:
        raise ValueError("ZIP size differs from appcast enclosure length")
    subprocess.run(["xcrun", "swift", str(ROOT / "scripts/verify_signature.swift"),
                    PUBLIC_KEY, release.signature, str(path)], check=True)
    with zipfile.ZipFile(path) as archive:
        info = plistlib.loads(archive.read("SwiftMiner.app/Contents/Info.plist"))
    # The published 1.46.8 archive predates the switch to direct HTTPS in 1.47.
    legacy = (release.version, release.build) == ("1.46.8", "2026121310")
    check_plist(info, release.version, release.build, feed_url=LEGACY_FEED_URL if legacy else FEED_URL)
    print("Stable ZIP length, Ed25519 signature and app Info.plist verified.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--development", nargs=2, metavar=("VERSION", "BUILD"))
    parser.add_argument("--built-plist", type=Path)
    archive = parser.add_mutually_exclusive_group()
    archive.add_argument("--archive", type=Path)
    archive.add_argument("--download", action="store_true")
    args = parser.parse_args()
    if args.built_plist and not args.development:
        parser.error("--built-plist requires --development")
    try:
        stable = latest(ROOT / "docs/appcast.xml")
        beta_path = ROOT / "docs/beta/appcast.xml"
        beta = latest(beta_path, beta=True) if beta_path.exists() else None
        check_pages(ROOT, stable, beta)
        if args.development:
            check_draft(ROOT, stable, *args.development)
        if args.built_plist:
            check_plist(plistlib.loads(args.built_plist.read_bytes()), *args.development)
        print(f"Release metadata checked for {stable.version} ({stable.build}).")
        if args.archive:
            verify_archive(stable, args.archive)
        elif args.download:
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "SwiftMiner.zip"
                subprocess.run(["curl", "--proto", "=https", "-fsSL", "--max-time", "180",
                                "-o", str(path), stable.url], check=True)
                verify_archive(stable, path)
    except (StampError, ValueError, OSError, KeyError, ElementTree.ParseError, zipfile.BadZipFile,
            plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
