"""Exercise the privacy gate in fresh local repositories with synthetic data."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from check_privacy import Finding, inspect


class PrivacyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        self.git("init", "-q")
        self.git("config", "user.name", "Sample")
        self.git("config", "user.email", "sample@users.noreply.github.com")
        self.stage("sample.md", "See test@example.org. Read OPENAI_API_KEY from the environment.")
        self.git("commit", "-qm", "Initial")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, env=self.env)

    def stage(self, name, data):
        file = self.repo / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(data)
        self.git("add", "-f", "--", name)

    def scan(self, *args, fails=False):
        script = Path(__file__).resolve().with_name("check_privacy.py")
        result = subprocess.run([sys.executable, "-B", str(script), *args], env=self.env, cwd=self.repo,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode, int(fails), result.stdout)
        self.assertNotIn("sensitive", result.stdout)
        return result.stdout

    def test_snapshot_and_index_ignore_worktree_edits(self):
        self.stage("sample.md", "sensitive@" + "test.invalid")
        (self.repo / "sample.md").write_text("clean")
        self.scan("HEAD")
        self.assertIn("email", self.scan("--staged", fails=True))

    def test_rejects_unreviewed_files_without_printing_names(self):
        for name in [".private/sensitive", "docs/checkpoint.md", ".env.local", "ios/Local.xcconfig",
                     "sensitive.log", "sensitive.jpg", "docs/phone.png", "sensitive.pem"]:
            with self.subTest(name=name):
                self.stage(name, "sensitive")
                self.scan("--staged", fails=True)
                self.git("restore", "--staged", "--", name)

    def test_removed_leak_still_fails_range(self):
        self.stage("sample.md", "sensitive " + "ghp_" + "X" * 32)
        self.git("commit", "-qm", "Added")
        self.stage("sample.md", "clean")
        self.git("commit", "-qm", "Removed")
        self.scan()
        self.scan("--range", "HEAD~1..HEAD")
        self.assertIn("credential", self.scan("--range", "HEAD~2..HEAD", fails=True))

    def test_rejects_commit_identity_and_message(self):
        self.git("commit", "--allow-empty", "-qm", "sensitive " + "ZZ" + "-123")
        self.assertIn("internal reference", self.scan(fails=True))
        self.git("config", "user.email", "sensitive@" + "test.invalid")
        self.assertIn("email", self.scan("--staged", fails=True))
        self.git("commit", "--allow-empty", "-qm", "Message")
        self.assertIn("email", self.scan(fails=True))

    def test_unreadable_range_fails_closed(self):
        self.scan("--range", "sensitive..HEAD", fails=True)
        self.scan("--range", "..HEAD", fails=True)

    def test_public_terms_and_reviewed_examples(self):
        examples = [
            "Wi-Fi, UTF-8, CI and HTTP/2", "dev@users.noreply.github.com", "noreply@github.com",
            "test@example.net", "https://display-test.vercel.app",
            "https://your-project.vercel.app", "https://your-tunnel.ngrok-free.dev",
            "https://display-test.ngrok-free.dev",
        ]
        for example in examples:
            inspect(example.encode(), "synthetic object")

    def test_private_hosts(self):
        for suffix in ["vercel.app", "ngrok-free.dev", "workers.dev", "display-test.vercel.app"]:
            with self.subTest(suffix=suffix):
                with self.assertRaisesRegex(Finding, "hosted address"):
                    inspect(("https://sensitive." + suffix + "/").encode(), "synthetic object")

    def test_personal_and_signing_data(self):
        for sample in ["/" + "Users/sensitive", "C:" + r"\Users\sensitive",
                       "https://linear." + "app/sensitive", "DEVELOPMENT_TEAM=" + "X" * 10,
                       "Bearer " + "X" * 32, "api_key=" + "X" * 32, "a\0b"]:
            with self.subTest(sample=sample):
                with self.assertRaises(Finding):
                    inspect(sample.encode(), "synthetic object")


if __name__ == "__main__":
    unittest.main()
