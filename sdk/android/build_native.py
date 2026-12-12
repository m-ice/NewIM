#!/usr/bin/env python3
"""Build the shared native SDK and JNI transport for the Android AAR."""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "storage" / "sqlite"))
import engine

CACHE = ROOT / "target" / "newim-android"
JNI_SOURCE = HERE / "src/main/jni/newim_jni.c"
INCLUDES = HERE.parent / "native" / "include"
MIN_SDK = 23
NDK_VERSION = "29.0.14206865"
TARGETS = {
    "arm64-v8a": "aarch64-linux-android",
    "x86_64": "x86_64-linux-android",
}
LIBRARY = "libnewim_jni.so"


def android_sdk():
    configured = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if configured:
        return Path(configured).resolve()
    relative = "Library/Android/sdk" if platform.system() == "Darwin" else "Android/Sdk"
    return Path.home() / relative


def ndk_tools():
    host = {"Darwin": "darwin-x86_64", "Linux": "linux-x86_64"}.get(platform.system())
    if host is None:
        raise RuntimeError("Build the Android SDK on macOS or Linux")
    path = android_sdk() / "ndk" / NDK_VERSION / "toolchains/llvm/prebuilt" / host / "bin"
    if not path.is_dir():
        raise RuntimeError(f"Install Android NDK {NDK_VERSION} in {android_sdk()}")
    return path


def sqlite_archive(clang, tools):
    compiler = subprocess.check_output([str(clang), "--version"], text=True, timeout=10)
    config = [str(clang.resolve()), compiler, engine.LOCK["archive_sha256"], engine.LOCK["flags"]]
    key = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
    directory = CACHE / "sqlite" / key
    archive = directory / "libsqlite3.a"
    if directory.is_dir():
        expected = (directory / "archive.sha256").read_text().strip()
        if engine.digest(archive) != expected:
            raise RuntimeError("Android SQLite archive checksum mismatch")
        return directory

    directory.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="sqlite-", dir=directory.parent) as temp:
        temp_root = Path(temp)
        staged = temp_root / "archive"
        staged.mkdir()
        obj = temp_root / "sqlite3.o"
        engine.command([str(clang), *engine.LOCK["flags"], "-c", str(engine.SOURCE / "sqlite3.c"), "-o", str(obj)])
        engine.command([str(tools / "llvm-ar"), "crs", str(staged / archive.name), str(obj)])
        (staged / "archive.sha256").write_text(engine.digest(staged / archive.name) + "\n")
        (staged / "identity").write_text(engine.LOCK["source_id"] + "\n")
        staged.rename(directory)
    return directory


def rust_archive(target, clang, sqlite):
    env = engine.cargo_environment(sqlite)
    destination = CACHE / "cargo"
    env["CARGO_TARGET_DIR"] = str(destination)
    env["CARGO_TARGET_" + target.upper().replace("-", "_") + "_LINKER"] = str(clang)
    argv = ["cargo", "rustc", "--locked", "--offline", "-p", "newim-sdk-native", "--lib",
            "--target", target, "--release", "--", "--print", "native-static-libs"]
    print("+", " ".join(argv), flush=True)
    built = subprocess.run(argv, cwd=ROOT, env=env, capture_output=True, text=True, timeout=180)
    print(built.stdout + built.stderr, end="", flush=True)
    built.check_returncode()
    marker = "note: native-static-libs: "
    flags = [shlex.split(line[len(marker):]) for line in built.stderr.splitlines() if line.startswith(marker)]
    if len(flags) != 1:
        raise RuntimeError("Rust native SDK linker flags missing")
    return destination / target / "release" / "libnewim_native.a", flags[0]


def build_abi(abi, target, tools, destination):
    clang = tools / (target + str(MIN_SDK) + "-clang")
    sqlite = sqlite_archive(clang, tools)
    native, flags = rust_archive(target, clang, sqlite)
    output = destination / abi
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="jni-", dir=output) as temp:
        binary = Path(temp) / LIBRARY
        engine.command([
            str(clang), "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", "-Werror", "-fvisibility=hidden",
            "-Wl,--exclude-libs,ALL", "-Wl,-z,defs", "-Wl,-z,max-page-size=16384",
            "-Wl,-soname," + LIBRARY,
            "-I", str(INCLUDES), str(JNI_SOURCE), str(native), *flags, "-o", str(binary),
        ])
        binary.replace(output / LIBRARY)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    tools = ndk_tools()
    engine.verify_source()
    CACHE.mkdir(parents=True, exist_ok=True)
    with (CACHE / "build.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for abi, target in TARGETS.items():
            build_abi(abi, target, tools, args.destination.resolve())


if __name__ == "__main__":
    main()
