from __future__ import annotations

import importlib.util
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
from xml.etree import ElementTree


SCRIPT_PATH = Path(__file__).parents[1] / "stamp_site_version.py"
SPEC = importlib.util.spec_from_file_location("stamp_site_version", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
STAMP = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = STAMP
SPEC.loader.exec_module(STAMP)

VERSION = "1.46.8"
URL = (
    "https://github.com/johnwatso/SwiftMiner/releases/download/"
    "v1.46.8/SwiftMiner-1.46.8.zip"
)


class StampSiteVersionTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.appcast = Path(self._tmp.name) / "appcast.xml"

    def write_appcast(self, version: str, url: str) -> None:
        root = ElementTree.Element("rss")
        item = ElementTree.SubElement(ElementTree.SubElement(root, "channel"), "item")
        ElementTree.SubElement(item, f"{{{STAMP.SPARKLE_NS}}}version").text = "2026121310"
        ElementTree.SubElement(
            item, f"{{{STAMP.SPARKLE_NS}}}shortVersionString"
        ).text = version
        ElementTree.SubElement(item, "enclosure", {"url": url})
        ElementTree.ElementTree(root).write(self.appcast, encoding="utf-8")

    def latest_release(self) -> tuple[str, str]:
        with mock.patch.object(STAMP, "APPCAST", self.appcast):
            return STAMP.latest_release()

    def test_accepts_the_shiphook_release_url(self) -> None:
        self.write_appcast(VERSION, URL)

        self.assertEqual(self.latest_release(), (VERSION, URL))

    def test_accepts_supported_two_component_versions(self) -> None:
        version = "1.46"
        url = (
            "https://github.com/johnwatso/SwiftMiner/releases/download/"
            "v1.46/SwiftMiner-macOS-1.46.zip"
        )

        STAMP.validate_release_metadata(version, url)

    def test_rejects_executable_or_unsupported_versions(self) -> None:
        unsafe_versions = [
            "1.46.8</script><script>alert(1)</script>",
            '1.46.8\" onload=\"alert(1)',
            "v1.46.8",
            "1.46.8-beta",
            "1.46.8.1",
            " 1.46.8",
        ]

        for version in unsafe_versions:
            with self.subTest(version=version):
                self.write_appcast(version, URL)
                with self.assertRaisesRegex(STAMP.StampError, "X.Y or X.Y.Z"):
                    self.latest_release()

    def test_rejects_redirects_and_context_breakouts(self) -> None:
        unsafe_urls = [
            URL.replace("https://", "http://"),
            URL.replace("github.com", "github.com.attacker.example"),
            URL.replace("github.com", "user@github.com"),
            URL.replace("johnwatso/SwiftMiner", "attacker/SwiftMiner"),
            URL.replace("/v1.46.8/", "/v1.46.7/"),
            f"{URL}?download=https://attacker.example/payload.zip",
            f"{URL}#' onload='alert(1)",
            f" {URL}",
            URL.replace("github.com", "git\nhub.com"),
            URL.replace("SwiftMiner-1.46.8.zip", "SwiftMiner-%2e%2e.zip"),
        ]

        for url in unsafe_urls:
            with self.subTest(url=url):
                with self.assertRaisesRegex(STAMP.StampError, "canonical SwiftMiner"):
                    STAMP.validate_release_metadata(VERSION, url)

    def test_contextual_replacements_preserve_valid_metadata(self) -> None:
        site = Path("/site")
        index = site / "index.html"
        download = site / "download" / "index.html"
        rendered = {
            index: (
                '<script type="application/ld+json">'
                '{"softwareVersion": "1.40.1"}</script>'
                '<span data-latest-version>v1.40.1</span>'
                '<span data-latest-version-raw>1.40.1</span>'
            ),
            download: (
                '<a id="manual-download" href="https://example.invalid/old.zip">Download</a>'
                "<script>var fallback = 'https://example.invalid/old.zip';</script>"
            ),
        }

        with mock.patch.object(STAMP, "SITE", site):
            for path, pattern, replacement in STAMP.substitutions(VERSION, URL):
                rendered[path], count = re.subn(pattern, replacement, rendered[path], count=1)
                self.assertEqual(count, 1)

        self.assertIn(f'"softwareVersion": "{VERSION}"', rendered[index])
        self.assertIn(f'<span data-latest-version>v{VERSION}</span>', rendered[index])
        self.assertIn(f'href="{URL}"', rendered[download])
        self.assertIn(f'var fallback = "{URL}";', rendered[download])

    def test_script_strings_neutralize_html_terminators(self) -> None:
        self.assertEqual(
            STAMP.script_string("</script>&"),
            r'"\u003c/script\u003e\u0026"',
        )


if __name__ == "__main__":
    unittest.main()
