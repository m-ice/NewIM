"""Build the desktop C SDK and link its reference host against the package."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SQLITE = ROOT / "sdk/storage/sqlite"
NATIVE = ROOT / "sdk/native"
NATIVE_PACKAGE = "newim-sdk-native"
MSVC_TARGET = "x86_64-pc-windows-msvc"
WINDOWS_LICENSES = (
    "licenses/windows-link-0.2.1-MIT.txt",
    "licenses/windows-sys-0.61.2-MIT.txt",
)


def host_path(target):
    return "bin/newim-native-host.exe" if target == MSVC_TARGET else "bin/newim-native-host"


def archive_path(target):
    return "lib/newim_native.lib" if target == MSVC_TARGET else "lib/libnewim_native.a"


def source_files(target):
    files = {
        "Cargo.lock": ROOT / "Cargo.lock",
        "THIRD_PARTY_NOTICES.md": ROOT / "THIRD_PARTY_NOTICES.md",
        "sqlite-source-lock.json": SQLITE / "source-lock.json",
        "include/newim_native.h": NATIVE / "include/newim_native.h",
    }
    if target == MSVC_TARGET:
        files.update({name: SQLITE / "windows" / name for name in WINDOWS_LICENSES})
    return files


def run(argv, *, env=None, timeout=180):
    return subprocess.run(argv, cwd=ROOT, env=env, timeout=timeout, check=True)


def output(*argv, env=None):
    return subprocess.check_output(argv, cwd=ROOT, env=env, timeout=30, text=True).strip()


def file_identity(path):
    with path.open("rb") as stream:
        return {"sha256": hashlib.file_digest(stream, "sha256").hexdigest(), "bytes": path.stat().st_size}


def sdk_version(lockfile):
    with lockfile.open("rb") as stream:
        packages = tomllib.load(stream)["package"]
    versions = [entry["version"] for entry in packages
                if entry["name"] == NATIVE_PACKAGE and "source" not in entry]
    if len(versions) != 1:
        raise RuntimeError("Desktop Cargo lockfile does not identify one native SDK version")
    return versions[0]


def source_commit(staging=None):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=ROOT, text=True, errors="surrogateescape",
                                       stderr=subprocess.DEVNULL, timeout=10).strip()

    paths = ["."]
    if staging is not None:
        staging = staging.resolve()
        if staging.is_relative_to(ROOT):
            paths.append(":(exclude,literal)" + staging.relative_to(ROOT).as_posix())
    try:
        root, _, revision = git("rev-parse", "--show-toplevel", "HEAD").rpartition("\n")
        if not revision or Path(root).resolve() != ROOT:
            return None
        if git("-c", "core.fsmonitor=false", "status", "--porcelain", "--untracked-files=all", "--", *paths):
            return None
        # Git status can omit edits marked skip-worktree or assume-unchanged.
        entries = git("ls-files", "-v", "-z").split("\0")
        if any(entry and not entry.startswith("H ") for entry in entries):
            return None
        if git("rev-parse", "HEAD") == revision:
            return revision
    except (FileNotFoundError, subprocess.CalledProcessError):
        return None
    return None


def rust_toolchain():
    pin = tomllib.loads((ROOT / "rust-toolchain.toml").read_text())["toolchain"]["channel"]
    rust = output("rustc", "-vV")
    cargo = output("cargo", "--version")
    info = dict(line.split(": ", 1) for line in rust.splitlines() if ": " in line)
    if info["release"] != pin or cargo.split()[1] != pin:
        raise RuntimeError(f"Rust and Cargo {pin} are required")
    target = info["host"]
    matrix = json.loads((HERE / "matrix.json").read_text())
    if not any(row["target"] == target and row["builder"] == "native" for row in matrix["targets"]):
        raise RuntimeError(f"No desktop packager for {target}")
    return target, rust, cargo


def build_archive(target, directory):
    engine = str(SQLITE / "engine.py")
    run([sys.executable, "-B", engine, "build"])
    cargo_target = ROOT / "target/desktop" / target
    minimum = os.environ.get("MACOSX_DEPLOYMENT_TARGET")
    if minimum and target.endswith("-apple-darwin"):
        cargo_target /= hashlib.sha256(minimum.encode()).hexdigest()[:16]
    env = dict(os.environ, CARGO_TARGET_DIR=str(cargo_target))
    cmd = [sys.executable, "-B", engine, "run", "cargo", "rustc", "-p", NATIVE_PACKAGE,
           "--lib", "--release", "--locked", "--offline", "--target", target, "--",
           "--print", "native-static-libs"]
    result = subprocess.run(cmd, cwd=ROOT, env=env, timeout=180, text=True, capture_output=True)
    print(result.stdout, end="", flush=True)
    print(result.stderr, end="", flush=True)
    result.check_returncode()
    lines = re.findall(r"^note: native-static-libs: (.+)$", result.stderr, re.M)
    if len(lines) != 1:
        raise RuntimeError("Rust did not report one linker flag list")
    archive = directory / archive_path(target)
    shutil.copyfile(cargo_target / target / "release" / archive.name, archive)
    link = lines[0].split() if target == MSVC_TARGET else shlex.split(lines[0])
    return archive, link


def link_host(target, host, archive, link):
    include = host.parent.parent / "include"
    source = NATIVE / "tests/host.c"
    if target == MSVC_TARGET:
        run(["cl.exe", "/nologo", "/std:c11", "/utf-8", "/W4", "/WX", "/MD",
             f"/I{include}", str(source), str(archive), f"/Fe{host}",
             f"/Fo{host.parent.parent.parent / 'host.obj'}", "/link", *link])
        return "MSVC " + os.environ["VCToolsVersion"]
    flags = []
    if target.endswith("-apple-darwin"):
        arch = "arm64" if target == "aarch64-apple-darwin" else "x86_64"
        flags = ["-arch", arch]
    run(["/usr/bin/cc", *flags, "-std=c11", "-Wall", "-Wextra", "-Werror", "-I",
         str(include), str(source), str(archive), *link, "-o", str(host)])
    return output("/usr/bin/cc", "--version").splitlines()[0]


def unix_binary_target(header):
    if header.startswith(b"\xcf\xfa\xed\xfe") and len(header) >= 32:
        # Thin, little-endian Mach-O 64.
        machine = int.from_bytes(header[4:8], "little")
        return {0x0100000C: "aarch64-apple-darwin", 0x01000007: "x86_64-apple-darwin"}.get(machine)
    if header.startswith(b"\x7fELF\x02\x01") and len(header) == 64:
        # ELFCLASS64 / ELFDATA2LSB.
        machine = int.from_bytes(header[18:20], "little")
        return {183: "aarch64-unknown-linux-gnu", 62: "x86_64-unknown-linux-gnu"}.get(machine)
    return None


def macos_archive_object(archive, start, size, header):
    filetype, count, length = struct.unpack_from("<III", header, 12)
    position = start + 32
    end = position + length
    if filetype != 1 or end > start + size:  # MH_OBJECT
        return False
    macos = False
    for _ in range(count):
        if position + 8 > end:
            return False
        archive.seek(position)
        command_header = archive.read(8)
        if len(command_header) != 8:
            return False
        command, width = struct.unpack("<II", command_header)
        if width < 8 or position + width > end:
            return False
        if command == 0x32:  # LC_BUILD_VERSION
            if width < 24 or archive.read(4) != b"\x01\0\0\0":  # PLATFORM_MACOS
                return False
            macos = True
        elif command == 0x24:  # LC_VERSION_MIN_MACOSX
            if width != 16:
                return False
            macos = True
        elif command in (0x25, 0x2F, 0x30):  # Other legacy Apple platforms
            return False
        position += width
    return position == end and macos


def archive_object_target(archive, size):
    start = archive.tell()
    header = archive.read(min(size, 64))
    target = unix_binary_target(header)
    if target is not None:
        if target.endswith("-apple-darwin"):
            return target if macos_archive_object(archive, start, size, header) else None
        return target if header[16:18] == b"\x01\0" else None  # ET_REL
    if len(header) < 20:
        return None
    amd64 = b"\x64\x86"
    if header.startswith(b"\0\0\xff\xff"):
        version, machine = struct.unpack_from("<HH", header, 4)
        # Short import headers use version zero; BigObj headers are at least 56 bytes.
        if machine == 0x8664 and (version == 0 or (version >= 2 and len(header) >= 56)):
            return MSVC_TARGET
    elif header[:2] == amd64 and header[16:18] == b"\0\0":
        return MSVC_TARGET
    return None


def verify_archive_target(path, target):
    end = path.stat().st_size
    tables = {b"/", b"//", b"/SYM64/", b"__.SYMDEF", b"__.SYMDEF SORTED",
              b"__.SYMDEF_64", b"__.SYMDEF_64 SORTED"}
    objects = 0
    with path.open("rb") as archive:
        if archive.read(8) != b"!<arch>\n":
            raise RuntimeError("Invalid desktop static archive signature")
        while archive.tell() < end:
            header = archive.read(60)
            size = header[48:58].strip()
            if header[58:] != b"`\n" or not size.isdigit():
                raise RuntimeError("Invalid desktop static archive member header")
            size = int(size)
            start = archive.tell()
            next_member = start + size + size % 2
            if next_member > end:
                raise RuntimeError("Truncated desktop static archive member")
            name = header[:16].rstrip()
            if name.startswith(b"#1/"):
                # BSD ar stores the long name at the start of the member body.
                length = name[3:]
                if not length.isdigit() or not 0 < int(length) <= size:
                    raise RuntimeError("Invalid desktop static archive member name")
                length = int(length)
                name = archive.read(min(length, 32)).rstrip(b"\0")
                archive.seek(start + length)
                size -= length
            if name not in tables:
                if archive_object_target(archive, size) != target:
                    raise RuntimeError(f"Desktop static archive member does not match {target}")
                objects += 1
            archive.seek(next_member)
    if not objects:
        raise RuntimeError("Desktop static archive does not contain object members")


def verify_host_target(host, target):
    with host.open("rb") as binary:
        header = binary.read(64)
        actual = unix_binary_target(header)
        if header.startswith(b"MZ") and len(header) == 64:
            # e_lfanew locates the PE signature, followed by the COFF header.
            offset = int.from_bytes(header[60:64], "little")
            if offset >= 64:
                binary.seek(offset)
                coff = binary.read(24)
                machine = int.from_bytes(coff[4:6], "little")
                optional_size = int.from_bytes(coff[20:22], "little")
                # The fixed PE32+ optional header is 112 bytes before data directories.
                if coff.startswith(b"PE\0\0") and machine == 0x8664 and optional_size >= 112:
                    optional = binary.read(optional_size)
                    if len(optional) == optional_size and optional.startswith(b"\x0b\x02"):
                        actual = MSVC_TARGET
    if actual != target:
        raise RuntimeError(f"Desktop reference host format or architecture does not match {target}")


def host_runtime(host, system):
    if system == "Windows":
        report = output("dumpbin.exe", "/nologo", "/headers", "/dependents", str(host),
                        env=dict(os.environ, VSLANG="1033"))
        machine = re.search(r"^\s*8664 machine \(x64\)\s*$", report, re.M | re.I)
        subsystem = re.search(r"^\s*(\d+\.\d+) subsystem version\s*$", report, re.M)
        dlls = re.findall(r"^[ \t]+([\w.-]+\.dll)[ \t]*$", report, re.M | re.I)
        if machine is None or subsystem is None or not dlls:
            raise RuntimeError("Missing Windows x64 PE or import metadata in the linked host")
        return {"name": "Windows", "pe_subsystem_version": subsystem[1], "imported_dlls": dlls}
    if system == "Darwin":
        loads = output("/usr/bin/otool", "-l", str(host))
        min_version = re.search(r"^\s*minos\s+(\d+(?:\.\d+)+)\s*$", loads, re.M)
        if min_version is None:
            raise RuntimeError("Missing macOS deployment target in the linked host")
        return {"name": "macOS", "linked_host_minimum": min_version[1]}
    versions = output("readelf", "--version-info", "--wide", str(host))
    glibc = re.findall(r"\bName: GLIBC_(\d+(?:\.\d+)+)\b", versions)
    if not glibc:
        raise RuntimeError("Missing GNU libc version requirements in the linked host")
    minimum = max(glibc, key=lambda version: tuple(map(int, version.split("."))))
    return {"name": "glibc", "linked_host_minimum": minimum}


def build_host(system):
    if system == "Darwin":
        os_version = platform.mac_ver()[0]
    elif system == "Windows":
        os_version = platform.win32_ver()[1]
    else:
        release = platform.freedesktop_os_release()
        os_version = release.get("PRETTY_NAME", release["ID"])
    return {"system": system, "os_version": os_version, "kernel": platform.release(), "machine": platform.machine()}


def package(destination):
    target, rust, cargo = rust_toolchain()
    system = platform.system()
    source = source_commit()
    destination = destination.absolute()
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".newim-sdk-", dir=destination.parent) as parent:
        directory = Path(parent) / "package"
        for name in ("bin", "lib"):
            (directory / name).mkdir(parents=True)
        sources = source_files(target)
        for name, path in sources.items():
            target_file = directory / name
            target_file.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, target_file)
        header = directory / "include/newim_native.h"
        archive, link = build_archive(target, directory)
        verify_archive_target(archive, target)
        host = directory / host_path(target)
        cc = link_host(target, host, archive, link)
        verify_host_target(host, target)
        abi = re.search(r"^#define NEWIM_NATIVE_ABI_VERSION (\d+)u$", header.read_text(), re.M)
        if abi is None:
            raise RuntimeError("Missing ABI version in the packaged header")
        dependencies = output("cargo", "tree", "--locked", "--offline", "--target", target,
                              "-p", NATIVE_PACKAGE, "--edges", "normal,build", "--prefix", "none",
                              "--format", "{p}")
        # Cargo prints absolute source paths for workspace crates.
        dependencies = sorted({line.split(" (")[0] for line in dependencies.splitlines()})
        if source is not None and source_commit(Path(parent)) != source:
            raise RuntimeError("Source changed during the desktop build")
        lockfile = directory / "Cargo.lock"
        if lockfile.read_bytes() != sources["Cargo.lock"].read_bytes():
            raise RuntimeError("Cargo lockfile changed during the desktop build")
        manifest = {
            "schema": 1, "source_commit": source, "target": target, "abi": int(abi[1]),
            "sdk_version": sdk_version(lockfile),
            "rustc": rust, "cargo": cargo, "cc": cc,
            "build_host": build_host(system),
            "link": link, "runtime": host_runtime(host, system), "dependencies": dependencies,
            "files": {name: file_identity(directory / name)
                      for name in (*sources, archive_path(target), host_path(target))},
        }
        (directory / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        directory.rename(destination)
    print(f"{target} ABI {manifest['abi']}: {destination}")
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    try:
        package(parser.parse_args().destination)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Desktop build failed: {error}\n")


if __name__ == "__main__":
    main()
