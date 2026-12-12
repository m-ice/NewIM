"""Use a WSL Linux Docker socket and check it can carry the desktop fixture."""

import argparse
import json
from pathlib import Path, PureWindowsPath
import subprocess
import sys
from tempfile import TemporaryDirectory

from build import ROOT

sys.path[:0] = [str(ROOT / "infra/db"), str(ROOT / "sdk/native/tests")]
from runtime import Commands, Database, Failure, LOCK, image_identity, locked_metadata
from tls_host import Pipe, require


class WSLCommands(Commands):
    def __init__(self, directory, distribution):
        if sys.platform != "win32":
            raise Failure("The desktop WSL fixture requires a Windows Python host")
        if not distribution.strip() or distribution.startswith("-"):
            raise Failure("Invalid WSL distribution name")
        super().__init__(directory)
        self.wsl = ["wsl.exe", "--distribution", distribution, "--user", "root", "--exec"]

    def docker_argv(self, argv):
        args = argv[1:]
        if args[0] == "cp" and PureWindowsPath(args[1]).is_absolute():
            result = super().run([*self.wsl, "wslpath", "-a", "-u", args[1]], label="wsl-copy-path")
            source = result.stdout.decode("utf-8").rstrip("\r\n")
            if not source.startswith("/") or "\n" in source or "\r" in source:
                raise Failure("wslpath did not return an absolute Linux path")
            args = ["cp", source, *args[2:]]
        return [*self.wsl, "docker", "--host=unix:///var/run/docker.sock", *args]

    def run(self, argv, **kwargs):
        if argv[0] == "docker":
            argv = self.docker_argv(argv)
        return super().run(argv, **kwargs)


def pull_fixture_image(commands):
    platform = "linux/amd64"
    # A containerd store indexes the pulled object by its top-level digest.
    selector = LOCK["repository"] + "@" + locked_metadata(platform)["manifest"]
    result = commands.run(["docker", "pull", "--platform", platform, selector],
                          timeout=180, label="wsl-locked-image-pull", check=False)
    if result.returncode:
        details = result.stderr.decode(errors="replace").strip()
        raise Failure(f"Docker could not pull the locked PostgreSQL image (exit {result.returncode}): {details}")
    return selector


def probe(commands):
    result = commands.run(["docker", "info", "--format", "{{json .}}"], label="wsl-docker-info")
    info = json.loads(result.stdout)
    require(info["OSType"] == "linux" and info["Architecture"] in ("x86_64", "amd64"),
            "WSL Docker must be linux/amd64")
    require(all(info.get(key) is True for key in ("MemoryLimit", "CpuCfsQuota", "PidsLimit")),
            "WSL Docker must enforce memory, CPU and process limits")
    print(f"WSL Docker {info['ServerVersion']} linux/amd64 with resource limits", flush=True)

    selector = pull_fixture_image(commands)
    image, platform = image_identity(commands)
    with Database(commands, image, platform) as db:
        print(f"PostgreSQL {LOCK['server_version_num']} from {selector}", flush=True)
        raw = commands.run(["docker", "inspect", "--format", "{{json .HostConfig}}", db.name],
                           label="wsl-fixture-limits").stdout
        settings = json.loads(raw)
        require(settings["NetworkMode"] == "none" and not settings["PortBindings"],
                "WSL PostgreSQL fixture must use an isolated network")
        require((settings["Memory"], settings["NanoCpus"], settings["PidsLimit"]) == (512 << 20, 2_000_000_000, 128),
                "WSL PostgreSQL fixture resource limits differ")

        source = commands.directory / "会话 probe.sh"
        source.write_text(
            "printf 'READY\\n'\nIFS= read -r line\nprintf 'ECHO %s\\n' \"$line\"\n"
            "IFS= read -r line\nprintf 'DONE\\n'\n", encoding="utf-8", newline="\n")
        commands.run(["docker", "cp", str(source), db.name + ":/tmp/stdio.sh"], label="wsl-probe-copy")
        argv = commands.docker_argv(["docker", "exec", "-i", db.name, "timeout", "20", "sh", "/tmp/stdio.sh"])
        with Pipe(argv) as stream:
            require(stream.request("windows") == "ECHO windows", "WSL fixture did not echo Windows stdin")
            stream.finish()
    print("Windows copied a path with spaces and exchanged live stdin/stdout with the locked PostgreSQL container")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("distribution")
    args = parser.parse_args()
    try:
        with TemporaryDirectory(prefix="newim-wsl-probe-") as temporary:
            probe(WSLCommands(Path(temporary) / "probe", args.distribution))
    except (OSError, ValueError, RuntimeError, KeyError, AssertionError, subprocess.SubprocessError) as error:
        parser.exit(1, f"WSL fixture check failed: {error}\n")


if __name__ == "__main__":
    main()
