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

    def test_notes_come_from_changelog_entry(self):
        self.commit("0.1.0", "提交标题不应出现在说明里")
        self.commit("0.2.0", "另一个提交")
        (self.root / "CHANGELOG.md").write_text(
            "# 更新记录\n\n## 0.2.0（2026-12-03）\n\n### Added\n- 用户可见的新功能。\n", encoding="utf-8")
        notes = release.generate_notes(self.root, "v0.2.0")
        self.assertIn("用户可见的新功能。", notes)
        self.assertIn("支持 Codex、MiniMax、DeepSeek 与 Antigravity", notes)
        self.assertNotIn("提交标题不应出现在说明里", notes)
        self.assertNotIn("另一个提交", notes)

    def test_missing_or_empty_changelog_entry_fails(self):
        self.commit("0.1.0", "初始功能")
        with self.assertRaises(ValueError):
            release.generate_notes(self.root, "v0.1.0")
        (self.root / "CHANGELOG.md").write_text(
            "# 更新记录\n\n## 0.3.0\n\n- 尚未发布的条目。\n", encoding="utf-8")
        with self.assertRaises(ValueError):
            release.generate_notes(self.root, "v0.1.0")
        (self.root / "CHANGELOG.md").write_text("# 更新记录\n\n## 0.1.0\n", encoding="utf-8")
        with self.assertRaises(ValueError):
            release.generate_notes(self.root, "v0.1.0")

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

    def test_check_release_validates_changelog(self):
        self.commit("0.1.0", "初始功能")
        with self.assertRaises(ValueError):
            release.check_release(self.root, "v0.1.0")
        (self.root / "CHANGELOG.md").write_text("# 更新记录\n\n## 0.1.0\n", encoding="utf-8")
        with self.assertRaises(ValueError):
            release.check_release(self.root, "v0.1.0")
        (self.root / "CHANGELOG.md").write_text("# 更新记录\n\n## 0.1.0\n\n- 正式条目。\n", encoding="utf-8")
        self.assertEqual(release.check_release(self.root, "v0.1.0"), "0.1.0")

    def test_prerelease_and_build_changelog_headers_do_not_match(self):
        self.commit("0.1.0", "初始功能")
        for header in ["0.1.0-beta", "0.1.0-rc.1", "0.1.0+build.1", "0.1.0rc1", "0.1.0_beta"]:
            (self.root / "CHANGELOG.md").write_text(
                f"# 更新记录\n\n## {header}\n\n- 预发布条目。\n", encoding="utf-8")
            with self.assertRaises(ValueError, msg=header):
                release.changelog_section(self.root, "0.1.0")
        (self.root / "CHANGELOG.md").write_text(
            "# 更新记录\n\n## 0.1.0 - 2026-12-03\n\n- 正式条目。\n", encoding="utf-8")
        self.assertIn("正式条目。", release.changelog_section(self.root, "0.1.0"))


if __name__ == "__main__":
    unittest.main()
