#!/usr/bin/env python3
"""Stamp the released version into the website's static fallbacks.

The landing page upgrades its version text and download link at runtime from the
GitHub releases API, but that is an unauthenticated cross-origin fetch against a
60-request/hour/IP limit. Whenever it fails the page falls back to whatever is
baked into the HTML, so those literals have to be right. Nothing updated them,
and they had drifted from 1.32 to eight releases behind.

`docs/appcast.xml` is the source of truth: ShipHook writes it, it is what tells
every installed copy which build is current, and the deploy workflow already
consumes it. This reads the newest item from it and rewrites the literals in
place. Read-only with respect to the appcast — see the warning in AGENTS.md.

Run with --check to fail instead of writing (used as a CI guard).
"""
from __future__ import annotations

import argparse
import html
import json
import re
import sys
from typing import Callable, Union
from pathlib import Path
from urllib.parse import urlsplit
from xml.etree import ElementTree

REPO_ROOT = Path(__file__).resolve().parent.parent
APPCAST = REPO_ROOT / "docs" / "appcast.xml"
SITE = REPO_ROOT / "Website" / "public"

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
VERSION_PATTERN = r"[0-9]+\.[0-9]+(?:\.[0-9]+)?"
RELEASE_PATH_PREFIX = "/johnwatso/SwiftMiner/releases/download"

Replacement = Union[str, Callable[[re.Match[str]], str]]


class StampError(RuntimeError):
    pass


def validate_release_metadata(version: str, url: str) -> None:
    """Reject appcast data that cannot be rendered as an official release."""
    if re.fullmatch(VERSION_PATTERN, version) is None:
        raise StampError("newest appcast short version must use X.Y or X.Y.Z")

    try:
        parsed = urlsplit(url)
    except ValueError as error:
        raise StampError(
            "newest appcast enclosure URL must be a canonical SwiftMiner GitHub release ZIP URL"
        ) from error

    expected_url = f"https://github.com{parsed.path}"
    expected_path = (
        rf"{re.escape(RELEASE_PATH_PREFIX)}/v{re.escape(version)}/"
        r"[A-Za-z0-9][A-Za-z0-9._-]*\.zip"
    )
    if (
        parsed.scheme != "https"
        or parsed.netloc != "github.com"
        or parsed.query
        or parsed.fragment
        or url != expected_url
        or re.fullmatch(expected_path, parsed.path) is None
    ):
        raise StampError(
            "newest appcast enclosure URL must be a canonical SwiftMiner GitHub release ZIP URL"
        )


def latest_release() -> tuple[str, str]:
    """(short version, download URL) of the newest appcast item."""
    if not APPCAST.is_file():
        raise StampError(f"no appcast at {APPCAST}")

    root = ElementTree.parse(APPCAST).getroot()
    items = root.findall(".//item")
    if not items:
        raise StampError(f"{APPCAST} has no <item> entries")

    def build_number(item: ElementTree.Element) -> int:
        text = (item.findtext(f"{{{SPARKLE_NS}}}version") or "").strip()
        return int(text) if text.isdigit() else -1

    newest = max(items, key=build_number)
    version = newest.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or ""
    enclosure = newest.find("enclosure")
    url = enclosure.get("url", "") if enclosure is not None else ""

    if not version:
        raise StampError("newest appcast item has no sparkle:shortVersionString")
    if not url:
        raise StampError("newest appcast item has no enclosure url")
    validate_release_metadata(version, url)
    return version, url


def script_string(value: str) -> str:
    """Encode a JSON/JavaScript string without leaving HTML script terminators."""
    return (json.dumps(value, ensure_ascii=True)
            .replace("<", r"\u003c")
            .replace(">", r"\u003e")
            .replace("&", r"\u0026"))


def substitutions(version: str, url: str) -> list[tuple[Path, str, Replacement]]:
    """(file, search regex, replacement) — each must match exactly once."""
    index = SITE / "index.html"
    download = SITE / "download" / "index.html"
    json_version = script_string(version)
    html_version = html.escape(version, quote=True)
    html_url = html.escape(url, quote=True)
    javascript_url = script_string(url)
    return [
        # Structured data. No script touches this one, so a stale value is served
        # to search engines verbatim.
        (index,
         rf'("softwareVersion":\s*)"{VERSION_PATTERN}"',
         lambda match: f"{match.group(1)}{json_version}"),
        # Hero: "Latest release: v1.40.1"
        (index,
         rf"(<span data-latest-version>v?){VERSION_PATTERN}(</span>)",
         lambda match: f"{match.group(1)}{html_version}{match.group(2)}"),
        # Footer CTA: "Version 1.40.1"
        (index,
         rf"(<span data-latest-version-raw>v?){VERSION_PATTERN}(</span>)",
         lambda match: f"{match.group(1)}{html_version}{match.group(2)}"),
        # Manual download link, shown when the redirect does not fire.
        (download,
         r'(id="manual-download" href=)"[^"]*"',
         lambda match: f'{match.group(1)}"{html_url}"'),
        # Same URL again as the redirect script's fallback.
        (download,
         r'''(var fallback = )(?:"[^"]*"|'[^']*');''',
         lambda match: f"{match.group(1)}{javascript_url};"),
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="report drift and exit non-zero instead of writing")
    args = parser.parse_args()

    try:
        version, url = latest_release()
    except StampError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2

    print(f"appcast reports {version} ({url})")

    edits: dict[Path, str] = {}
    drift: list[str] = []
    for path, pattern, replacement in substitutions(version, url):
        if not path.is_file():
            print(f"error: missing {path}", file=sys.stderr)
            return 2
        text = edits.get(path, path.read_text(encoding="utf-8"))
        updated, count = re.subn(pattern, replacement, text, count=1)
        if count != 1:
            # A miss means the markup moved; fail loudly rather than deploy a
            # page whose version silently stopped being stamped.
            print(f"error: pattern did not match in {path.relative_to(REPO_ROOT)}: {pattern}",
                  file=sys.stderr)
            return 2
        if updated != text:
            drift.append(str(path.relative_to(REPO_ROOT)))
        edits[path] = updated

    if not drift:
        print("already current, nothing to stamp")
        return 0

    if args.check:
        print("stale version literals in: " + ", ".join(sorted(set(drift))), file=sys.stderr)
        print("run: python3 scripts/stamp_site_version.py", file=sys.stderr)
        return 1

    for path, text in edits.items():
        path.write_text(text, encoding="utf-8")
    print("stamped: " + ", ".join(sorted(set(drift))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
