from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "publish_sparkle_release.sh"


class PublisherTests(unittest.TestCase):
    """Use a local bare remote and a fake publisher. No credentials or network."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.repo = root / "checkout"
        self.repo.mkdir()
        self.remote = root / "remote.git"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(
            PATH=f"{root}:{os.environ['PATH']}", GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_NOSYSTEM="1", SPARKLE_PUBLISHER_CONFIGURATION="Release",
            SPARKLE_PUBLISHER_DERIVED_DATA_PATH=str(root), SHIPHOOK_RELEASE_CHANNEL="stable",
        )
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("init", "--bare", "-b", "main", str(self.remote))
        self.git("remote", "add", "origin", str(self.remote))
        (self.repo / "docs/beta").mkdir(parents=True)
        (self.repo / "docs/release-notes").mkdir()
        for name in ("appcast.xml", "beta/appcast.xml"):
            (self.repo / "docs" / name).write_text("original\n")
        self.git("add", "docs")
        self.git("commit", "-m", "base")
        self.git("push", "origin", "main")
        self.base = self.git("rev-parse", "HEAD")
        build = root / "xcodebuild"
        build.write_text("#!/bin/sh\nexit 0\n")
        build.chmod(0o755)
        self.stub = root / "Build/Products/Release/SparklePublisher"
        self.stub.parent.mkdir(parents=True)

    def git(self, *args):
        return subprocess.check_output(
            ["git", *args], cwd=self.repo, env=self.env, text=True, stderr=subprocess.PIPE
        ).strip()

    def publish(self, script, *args, success=False):
        self.stub.write_text('#!/bin/sh\nset -eu\ncd "$SWIFTMINER_ROOT"\ntouch ../ran\n' + script + "\n")
        self.stub.chmod(0o755)
        result = subprocess.run(
            ["bash", str(SCRIPT), "1.2.3", "../app.zip", "--working-dir", str(self.repo), *args],
            cwd=self.repo, env=self.env, text=True, capture_output=True,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        if not success:
            self.assertEqual(self.git("--git-dir", str(self.remote), "rev-parse", "main"), self.base)

    def test_unrelated_staged_change_blocks_unchanged_and_changed_feed(self):
        (self.repo / "unrelated.txt").write_text("work")
        self.git("add", "unrelated.txt")
        for script in ("", "echo changed > docs/appcast.xml"):
            with self.subTest(script=script):
                self.publish(script)
                self.assertFalse((self.repo.parent / "ran").exists())
                self.assertEqual(self.git("diff", "--cached", "--name-only"), "unrelated.txt")
                self.assertEqual(self.git("rev-parse", "HEAD"), self.base)

    def test_staging_during_publish_stops_the_push(self):
        self.publish("echo feed > docs/appcast.xml\necho work > unrelated.txt\ngit add unrelated.txt")
        self.assertEqual(self.git("diff", "--cached", "--name-only"), "unrelated.txt")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.base)

    def test_wrong_branch_and_unpushed_commits_block_publication(self):
        self.git("checkout", "-b", "feature")
        self.publish("")
        self.git("checkout", "main")
        self.git("commit", "--allow-empty", "-m", "unpublished")
        self.publish("")
        self.assertFalse((self.repo.parent / "ran").exists())

    def test_noop_creates_no_commit(self):
        self.publish("", success=True)
        self.assertEqual(self.git("rev-parse", "HEAD"), self.base)

    def test_only_expected_paths_reach_main(self):
        self.publish("echo feed > docs/appcast.xml\necho extra > local.txt", success=True)
        self.assertEqual(self.git("--git-dir", str(self.remote), "diff", "--name-only",
                                  self.base, "main"), "docs/appcast.xml")

    def test_beta_with_notes(self):
        self.publish("echo beta > docs/beta/appcast.xml\necho note > docs/release-notes/1.2.3.html",
                     "--channel", "beta", "--release-notes", "../notes.html", success=True)
        self.assertEqual(self.git("--git-dir", str(self.remote), "diff", "--name-only",
                                  self.base, "main"), "docs/beta/appcast.xml\ndocs/release-notes/1.2.3.html")

    def test_skip_leaves_output_for_review(self):
        self.publish("echo feed > docs/appcast.xml", "--skip-appcast-commit", success=True)
        self.assertEqual(self.git("rev-parse", "HEAD"), self.base)
        self.assertEqual(self.git("diff", "--name-only"), "docs/appcast.xml")
