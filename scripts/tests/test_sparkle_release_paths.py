from __future__ import annotations

import base64
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import verify_release as verify

SIGNATURE = base64.b64encode(bytes(64)).decode()
ENCLOSURE = (f'<enclosure url="https://github.com/johnwatso/SwiftMiner/releases/download/v1.2.3/test.zip" length="42" '
             f'sparkle:edSignature="{SIGNATURE}"/>')
FEED = f"""<rss xmlns:sparkle="{verify.SPARKLE[1:-1]}"><channel><item>
<sparkle:version>2026121310</sparkle:version>
<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>
{ENCLOSURE}</item></channel></rss>"""
PAGE = """<h1>SwiftMiner 1.2.3</h1><p class="meta">Build 2026121310</p>
<p class="intro">Published</p><section>Changes</section>"""


class SparkleReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.feed = self.root / "docs/appcast.xml"
        self.page = self.root / "Documentation/ReleaseNotes/1.2.3.html"
        self.draft = self.root / "Documentation/ReleaseDrafts/1.2.3.html"
        self.site = self.root / "Website/public/release-notes"
        for path in (self.feed.parent, self.page.parent, self.draft.parent, self.site,
                     self.root / "SwiftMiner.xcodeproj", self.root / "scripts"):
            path.mkdir(parents=True)
        self.feed.write_text(FEED)
        self.page.write_text(PAGE)
        self.draft.write_text(PAGE.replace("2026121310", "2026121608").replace("Published", "Draft"))
        (self.site / self.page.name).write_text(PAGE)
        (self.site / "index.html").write_text('<a href="1.2.3.html">SwiftMiner</a>')
        (self.root / "project.yml").write_text(
            'MARKETING_VERSION: "1.2.3"\nCURRENT_PROJECT_VERSION: "2026121608"\n'
            f'SPARKLE_PUBLIC_ED_KEY: "{verify.PUBLIC_KEY}"\n'
        )
        (self.root / "SwiftMiner.xcodeproj/project.pbxproj").write_text("CURRENT_PROJECT_VERSION = 2026121608;")
        for script in ("build_release_notes.py", "bump_build_number.sh", "verify_release.py",
                       "preflight_release.sh", "stamp_site_version.py"):
            shutil.copy(ROOT / "scripts" / script, self.root / "scripts")
        self.info = dict(CFBundleShortVersionString="1.2.3", CFBundleVersion="2026121310",
                         SUFeedURL=verify.FEED_URL, SUPublicEDKey=verify.PUBLIC_KEY)

    def run_script(self, name, *args, success=True):
        env = {k: v for k, v in os.environ.items() if not k.startswith("SWIFTMINER_")}
        result = subprocess.run(["bash", str(self.root / "scripts" / name), *args],
                                env=dict(env, SWIFTMINER_SKIP_BUILD="1"), capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stderr

    def test_target_version_conflicts_fail_before_editing(self):
        project = self.root / "project.yml"
        original = project.read_text()
        for setting in ('MARKETING_VERSION: "1.2.4"', 'CURRENT_PROJECT_VERSION: "2026121611"'):
            with self.subTest(setting=setting):
                fixture = original + setting + "\n"
                project.write_text(fixture)
                for script in ("bump_build_number.sh", "preflight_release.sh"):
                    self.assertIn("conflicting", self.run_script(script, success=False))
                    self.assertEqual(project.read_text(), fixture)

    def test_bump_changes_only_development_build_and_draft(self):
        self.run_script("bump_build_number.sh", "2026121611")
        self.assertIn("Build 2026121611", self.draft.read_text())
        self.assertIn("2026121611", (self.root / "SwiftMiner.xcodeproj/project.pbxproj").read_text())
        self.assertEqual(self.page.read_text(), PAGE)
        self.assertEqual((self.site / self.page.name).read_text(), PAGE)
        self.assertEqual(self.feed.read_text(), FEED)
        self.run_script("preflight_release.sh")

    def test_preflight_rejects_missing_or_malformed_enclosure(self):
        for enclosure in ("", ENCLOSURE.replace(SIGNATURE, ""), ENCLOSURE.replace(SIGNATURE, "placeholder"),
                          ENCLOSURE.replace("42", "0"), ENCLOSURE.replace("https:", "http:")):
            with self.subTest(enclosure=enclosure):
                self.feed.write_text(FEED.replace(ENCLOSURE, enclosure))
                self.run_script("preflight_release.sh", success=False)

    def test_empty_beta_allowed_but_empty_stable_rejected(self):
        self.feed.write_text("<rss><channel/></rss>")
        self.assertIsNone(verify.latest(self.feed, beta=True))
        with self.assertRaises(ValueError):
            verify.latest(self.feed)

    def test_latest_is_selected_by_build(self):
        old = FEED[FEED.index("<item>"):FEED.index("</channel>")].replace("2026121310", "2026121209")
        self.feed.write_text(FEED.replace("<channel>", "<channel>" + old))
        self.assertEqual(verify.latest(self.feed).build, "2026121310")

    def test_preflight_rejects_published_draft_even_if_structurally_valid(self):
        self.page.write_text(self.draft.read_text())
        self.assertIn("Build 2026121310", self.run_script("preflight_release.sh", success=False))

    def test_stale_draft_does_not_block_website_but_fails_preflight(self):
        self.draft.write_text(PAGE)
        verify.check_pages(self.root, verify.latest(self.feed), None)
        self.assertIn("Build 2026121608", self.run_script("preflight_release.sh", success=False))

    def test_future_version_is_not_public(self):
        self.page.with_name("1.2.4.html").write_text(PAGE.replace("1.2.3", "1.2.4"))
        with self.assertRaisesRegex(ValueError, "ReleaseDrafts"):
            verify.check_pages(self.root, verify.latest(self.feed), None)

    def test_link_must_point_to_published_version(self):
        link = "<sparkle:releaseNotesLink>https://swiftminer.app/release-notes/1.2.3.html</sparkle:releaseNotesLink>"
        self.feed.write_text(FEED.replace("</item>", link + "</item>"))
        verify.check_pages(self.root, verify.latest(self.feed), None)
        self.feed.write_text(FEED.replace("</item>", link.replace("1.2.3", "1.2.2") + "</item>"))
        with self.assertRaisesRegex(ValueError, "Unresolved"):
            verify.check_pages(self.root, verify.latest(self.feed), None)

    def test_built_plist_must_have_exact_update_settings_and_versions(self):
        verify.check_plist(self.info, "1.2.3", "2026121310")
        for key in self.info:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                verify.check_plist({**self.info, key: ""}, "1.2.3", "2026121310")

    def test_only_the_published_1468_archive_uses_the_github_redirect(self):
        path = self.root / "test.zip"
        for version, build in (("1.46.8", "2026121310"), ("1.47", "2026121710")):
            info = dict(self.info, CFBundleShortVersionString=version, CFBundleVersion=build,
                        SUFeedURL=verify.LEGACY_FEED_URL)
            with self.assertRaisesRegex(ValueError, "SUFeedURL"):
                verify.check_plist(info, version, build)
            with ZipFile(path, "w") as archive:
                archive.writestr("SwiftMiner.app/Contents/Info.plist", plistlib.dumps(info))
            self.feed.write_text(FEED.replace("1.2.3", version).replace("2026121310", build)
                                 .replace('length="42"', f'length="{path.stat().st_size}"'))
            with patch.object(subprocess, "run"):
                if version == "1.46.8":
                    verify.verify_archive(verify.latest(self.feed), path)
                else:
                    with self.assertRaisesRegex(ValueError, "SUFeedURL"):
                        verify.verify_archive(verify.latest(self.feed), path)

    def test_archive_checks_size_signature_result_and_released_build(self):
        path = self.root / "test.zip"
        with ZipFile(path, "w") as archive:
            archive.writestr("SwiftMiner.app/Contents/Info.plist", plistlib.dumps(self.info))
        with self.assertRaisesRegex(ValueError, "size"):
            verify.verify_archive(verify.latest(self.feed), path)
        self.feed.write_text(FEED.replace('length="42"', f'length="{path.stat().st_size}"'))
        with patch.object(subprocess, "run", side_effect=subprocess.CalledProcessError(1, "swift")):
            with self.assertRaises(subprocess.CalledProcessError):
                verify.verify_archive(verify.latest(self.feed), path)
        with patch.object(subprocess, "run"):
            self.feed.write_text(self.feed.read_text().replace("2026121310", "2026121608"))
            with self.assertRaisesRegex(ValueError, "CFBundleVersion"):
                verify.verify_archive(verify.latest(self.feed), path)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "requires CryptoKit")
    def test_cryptokit_rejects_well_formed_signature_for_wrong_data(self):
        path = self.root / "test.zip"
        path.write_bytes(b"x" * 42)
        result = subprocess.run(
            ["xcrun", "swift", str(ROOT / "scripts/verify_signature.swift"),
             verify.PUBLIC_KEY, SIGNATURE, str(path)], capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not be verified", result.stderr)

    def test_website_checks_generated_notes_before_upload(self):
        workflow = (ROOT / ".github/workflows/deploy-website.yml").read_text()
        steps = ("python3 scripts/build_release_notes.py --check", "python3 scripts/build_release_notes.py\n",
                 "python3 scripts/verify_release.py", "actions/upload-pages-artifact")
        offsets = [workflow.index(step) for step in steps]
        self.assertEqual(offsets, sorted(offsets))


if __name__ == "__main__":
    unittest.main()
