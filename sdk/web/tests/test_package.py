import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import build


class PackageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.client = self.write("sdk/web/src/client.mjs", "export const version = 1;\n")
        self.write("sdk/web/README.md", "Web SDK\n")
        self.write("sdk/web/THIRD_PARTY_NOTICES.md", "Web notices\n")
        self.write("sdk/web/licenses/runtime.txt", "Web runtime license\n")
        self.write("THIRD_PARTY_NOTICES.md", "Notices\n")
        self.write("third_party/licenses/sqlite.txt", "SQLite license\n")
        self.write("sdk/web/wasm/Cargo.lock", '[[package]]\nname = "newim-sdk-web"\nversion = "1.2.3"\n')
        self.write("sdk/storage/sqlite/source-lock.json", "{}\n")
        self.write("specs/sdk/native-abi.md", "Native ABI\n")
        self.write(".gitignore", "target/\n*.ignored.mjs\n")
        self.wasm = self.write("target/newim_web.wasm", "test WASM\n")
        self.destination = self.root / "packages/web"
        self.enterContext(patch.multiple(build, ROOT=self.root, HERE=self.root / "sdk/web"))
        self.build_wasm = self.enterContext(patch.object(build, "build_wasm", return_value=self.wasm))

    def write(self, path, content):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
        return target

    def git(self, *argv):
        return subprocess.check_output(
            ["git", "-c", "user.name=Package Test", "-c", "user.email=test@example.invalid",
             "-c", "commit.gpgsign=false", *argv],
            cwd=self.root, text=True, timeout=10,
        ).strip()

    def start_checkout(self):
        self.git("init", "--quiet")
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "Fixture")
        return self.git("rev-parse", "HEAD")

    def manifest(self):
        build.package(self.destination)
        return json.loads((self.destination / "manifest.json").read_text(encoding="utf-8"))

    def test_clean_checkout_sets_source_commit_at_an_unignored_destination(self):
        revision = self.start_checkout()
        manifest = self.manifest()
        self.assertEqual(manifest["source_commit"], revision)
        self.assertEqual(manifest["sdk_version"], "1.2.3")
        asset = manifest["files"]["sdk/web/src/client.mjs"]
        self.assertEqual(asset["sha256"], hashlib.sha256(self.client.read_bytes()).hexdigest())

    def test_tracked_edit_has_no_source_commit(self):
        self.start_checkout()
        self.client.write_text("export const version = 2;\n", encoding="utf-8")
        self.assertIsNone(self.manifest()["source_commit"])

    def test_ignored_input_copied_into_the_package_has_no_source_commit(self):
        self.start_checkout()
        self.write("sdk/web/src/fixture.ignored.mjs", "export {};\n")
        self.assertIsNone(self.manifest()["source_commit"])

    def package_with_hidden_edit(self, flag):
        self.start_checkout()
        self.git("update-index", flag, "--", self.client.relative_to(self.root).as_posix())
        self.client.write_text("export const version = 2;\n", encoding="utf-8")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertIsNone(self.manifest()["source_commit"])
        self.assertEqual((self.destination / "sdk/web/src/client.mjs").read_bytes(),
                         self.client.read_bytes())

    def test_assume_unchanged_entry_has_no_source_commit(self):
        self.package_with_hidden_edit("--assume-unchanged")

    def test_skip_worktree_entry_has_no_source_commit(self):
        self.package_with_hidden_edit("--skip-worktree")

    def test_source_archive_build_has_no_source_commit(self):
        self.assertIsNone(self.manifest()["source_commit"])

    def test_change_during_the_build_does_not_publish_a_package(self):
        self.start_checkout()

        def build_after_edit():
            self.client.write_text("export const version = 2;\n", encoding="utf-8")
            return self.wasm

        self.build_wasm.side_effect = build_after_edit
        with self.assertRaisesRegex(RuntimeError, "Source changed during the Web build"):
            build.package(self.destination)
        self.assertFalse(self.destination.exists())


if __name__ == "__main__":
    unittest.main()
