from pathlib import Path
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import call, patch

from wsl_check import Commands, Failure, LOCK, WSLCommands, pull_fixture_image


class WSLCommandsTests(unittest.TestCase):
    def setUp(self):
        temporary = self.enterContext(TemporaryDirectory())
        self.directory = Path(temporary) / "commands"
        with patch("wsl_check.sys.platform", "win32"):
            self.commands = WSLCommands(self.directory, "newim-tls-test")
        self.wsl = ["wsl.exe", "--distribution", "newim-tls-test", "--user", "root", "--exec"]
        self.docker = self.wsl + ["docker", "--host=unix:///var/run/docker.sock"]

    def test_docker_copy_translates_only_the_windows_source(self):
        source = r"D:\Dev Path\会话 test"
        mapped = "/mnt/d/Dev Path/会话 test"
        destination = "sandbox:/tmp/test"
        outputs = [CompletedProcess([], 0, (mapped + "\r\n").encode()), CompletedProcess([], 0)]
        with patch.object(Commands, "run", side_effect=outputs) as run:
            self.commands.run(["docker", "cp", source, destination], label="copy")
        self.assertEqual(run.call_args_list, [
            call(self.wsl + ["wslpath", "-a", "-u", source], label="wsl-copy-path"),
            call(self.docker + ["cp", mapped, destination], label="copy"),
        ])

    def test_sql_and_interactive_go_process_use_the_same_socket(self):
        args = ["exec", "-i", "sandbox", "/tmp/conversationsynchttp.test"]
        self.assertEqual(self.commands.docker_argv(["docker", *args]), self.docker + args)
        sql = ["exec", "-i", "sandbox", "psql"]
        with patch.object(Commands, "run") as run:
            self.commands.run(["docker", *sql], data=b"SELECT 1;\n", label="sql")
        run.assert_called_once_with(self.docker + sql, data=b"SELECT 1;\n", label="sql")

    def test_does_not_change_host_commands(self):
        argv = ["go", "test", "./tests/integration/conversationsynchttp"]
        with patch.object(Commands, "run") as run:
            self.commands.run(argv)
        run.assert_called_once_with(argv)

    def test_invalid_path_translation_never_copies(self):
        outputs = (b"relative\n", b"/mnt/c/first\n/mnt/c/second\n")
        for stdout in outputs:
            result = CompletedProcess([], 0, stdout)
            with self.subTest(stdout=stdout), patch.object(Commands, "run", return_value=result) as run:
                with self.assertRaisesRegex(Failure, "absolute Linux path"):
                    self.commands.run(["docker", "cp", r"C:\work\test", "sandbox:/tmp/test"])
                self.assertEqual(run.call_count, 1)

    def test_wsl_requires_windows(self):
        with patch("wsl_check.sys.platform", "linux"), self.assertRaisesRegex(Failure, "Windows Python"):
            WSLCommands(self.directory / "rejected", "newim-tls-test")

    def test_pull_addresses_the_locked_platform_manifest(self):
        platform = "linux/amd64"
        selector = LOCK["repository"] + "@" + LOCK["platforms"][platform]["manifest"]
        with patch.object(Commands, "run", return_value=CompletedProcess([], 0)) as run:
            self.assertEqual(pull_fixture_image(self.commands), selector)
        run.assert_called_once_with(self.docker + ["pull", "--platform", platform, selector],
                                    timeout=180, label="wsl-locked-image-pull", check=False)
