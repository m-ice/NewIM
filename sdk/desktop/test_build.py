from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import build
import check


class MatrixTests(unittest.TestCase):
    def test_native_matrix_is_independent_of_web_sources(self):
        temporary = self.enterContext(tempfile.TemporaryDirectory())
        root = Path(temporary)
        (root / "rust-toolchain.toml").write_bytes((build.ROOT / "rust-toolchain.toml").read_bytes())
        self.enterContext(patch.object(check, "ROOT", root))

        native = check.matrix(native=True)
        self.assertIn(build.MSVC_TARGET, {row["target"] for row in native["targets"]})
        self.assertNotIn("web", native)
        with self.assertRaisesRegex(RuntimeError, "Incomplete browser target matrix"):
            check.matrix()

        web = root / "sdk/web"
        (web / "src").mkdir(parents=True)
        (web / "src/client.mjs").touch()
        (web / "README.md").write_text("Web SDK\n", encoding="utf-8")
        self.assertEqual(check.matrix()["web"]["entry"], "sdk/web/src/client.mjs")


class SourceCommitTests(unittest.TestCase):
    def setUp(self):
        temporary = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(temporary).resolve()
        self.host = self.root / "sdk/native/tests/host.c"
        self.host.parent.mkdir(parents=True)
        self.host.write_text("/* Original host */\n", encoding="utf-8")
        self.enterContext(patch.object(build, "ROOT", self.root))
        self.git("init", "--quiet")
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "Fixture")
        self.revision = self.git("rev-parse", "HEAD")

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Package Test", "-c", "user.email=test@example.invalid",
             "-c", "commit.gpgsign=false", *args],
            cwd=self.root, text=True, timeout=10,
        ).strip()

    def test_clean_checkout(self):
        self.assertEqual(build.source_commit(), self.revision)

    def test_source_archive_under_another_checkout(self):
        with patch.object(build, "ROOT", self.root / "sdk"):
            self.assertIsNone(build.source_commit())

    def test_tracked_edit(self):
        self.host.write_text("/* Edited host */\n", encoding="utf-8")
        self.assertIsNone(build.source_commit())

    def assert_hidden_edit_has_no_source_commit(self, flag):
        self.git("update-index", flag, "--", self.host.relative_to(self.root).as_posix())
        self.host.write_text("/* Edited host */\n", encoding="utf-8")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertIsNone(build.source_commit())

    def test_assume_unchanged_edit(self):
        self.assert_hidden_edit_has_no_source_commit("--assume-unchanged")

    def test_skip_worktree_edit(self):
        self.assert_hidden_edit_has_no_source_commit("--skip-worktree")

    def test_only_excludes_staging_directory(self):
        staging = self.root / "packages/.newim-sdk-fixture"
        staging.mkdir(parents=True)
        (staging / "Cargo.lock").touch()
        self.assertIsNone(build.source_commit())
        self.assertEqual(build.source_commit(staging), self.revision)
        (staging.parent / "unrelated.c").touch()
        self.assertIsNone(build.source_commit(staging))


if __name__ == "__main__":
    unittest.main()
