import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class BuildCheckoutTests(unittest.TestCase):
    def test_build_preserves_the_callers_checkout(self):
        script = Path(__file__).parents[2] / "scripts/build_swiftminer.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            checkout = root / "local checkout"
            (checkout / "scripts").mkdir(parents=True)
            entry = checkout / "scripts" / script.name
            shutil.copy2(script, entry)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-C", str(checkout), *args], text=True
                ).strip()

            git("init", "-q", "-b", "main")
            (checkout / ".gitignore").write_text(".swiftpm/\n")
            (checkout / "source").write_text("committed")
            git("add", ".")
            git("-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "-c", "commit.gpgsign=false", "commit", "-qm", "fixture")
            git("remote", "add", "origin", str(checkout))
            git("checkout", "-qb", "feature")
            revision = git("rev-parse", "HEAD")
            (checkout / ".swiftpm").mkdir()
            files = {"source": "edited", "new.swift": "untracked", ".swiftpm/local": "ignored"}
            for name, value in files.items():
                (checkout / name).write_text(value)

            stub = root / "xcodebuild"
            stub.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            stub.chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}",
                       SWIFTMINER_CONFIGURATION="Debug", SWIFTMINER_SCHEME="Fixture")
            args = subprocess.check_output(["bash", str(entry)], cwd=root, env=env, text=True).splitlines()
            self.assertEqual(args[:6], ["-project", str(checkout.resolve() / "SwiftMiner.xcodeproj"),
                                       "-scheme", "Fixture", "-configuration", "Debug"])
            self.assertEqual(args[-1], "build")
            self.assertEqual(git("branch", "--show-current"), "feature")
            self.assertEqual(git("rev-parse", "HEAD"), revision)
            for name, value in files.items():
                self.assertEqual((checkout / name).read_text(), value)
