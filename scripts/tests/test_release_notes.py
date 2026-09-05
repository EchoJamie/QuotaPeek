import importlib.util
import pathlib
import plistlib
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("release_notes", pathlib.Path(__file__).resolve().parents[1] / "release-notes.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseNotesTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Release Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "tag.gpgsign", "false")
        (self.root / "Resources").mkdir()

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True, stderr=subprocess.PIPE)

    def commit(self, version, message):
        with (self.root / "Resources/Info.plist").open("wb") as output:
            plistlib.dump({"CFBundleShortVersionString": version}, output)
        self.git("add", ".")
        self.git("commit", "-qm", message)
        self.git("tag", f"v{version}")

    def test_first_release_includes_direct_commits(self):
        self.commit("0.1.0", "初始功能")
        notes = release.generate_notes(self.root, "v0.1.0")
        self.assertIn("初始功能", notes)
        self.assertIn("QuotaPeek-0.1.0.dmg", notes)
        self.assertIn("首个版本", notes)

    def test_next_release_only_includes_new_commits(self):
        self.commit("0.1.0", "旧功能")
        self.commit("0.2.0", "新的功能")
        notes = release.generate_notes(self.root, "v0.2.0")
        self.assertNotIn("旧功能", notes)
        self.assertIn("新的功能", notes)
        self.assertIn("相对 v0.1.0", notes)

    def test_mismatched_or_nonstandard_version_fails(self):
        self.commit("0.1.0", "初始功能")
        for tag in ["v0.2.0", "v0.1", "v0.1.0-beta", 'v0.1.0"']:
            with self.assertRaises(ValueError):
                release.check_version(self.root, tag)

    def test_tag_must_point_at_current_commit(self):
        self.commit("0.1.0", "初始功能")
        self.git("commit", "--allow-empty", "-qm", "后续提交")
        with self.assertRaises(ValueError):
            release.check_version(self.root, "v0.1.0")


if __name__ == "__main__":
    unittest.main()
