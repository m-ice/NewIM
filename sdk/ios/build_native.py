#!/usr/bin/env python3
"""Build the NewIM C ABI and locked SQLite into iOS device and simulator archives."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "storage" / "sqlite"))
import engine

MIN_IOS = "16.0"
TARGETS = [
    ("aarch64-apple-ios", "arm64-apple-ios" + MIN_IOS, "iphoneos"),
    ("aarch64-apple-ios-sim", "arm64-apple-ios" + MIN_IOS + "-simulator", "iphonesimulator"),
    ("x86_64-apple-ios", "x86_64-apple-ios" + MIN_IOS + "-simulator", "iphonesimulator"),
]
CACHE = ROOT / "target" / "newim-ios"
HEADER = HERE.parent / "native" / "include" / "newim_native.h"
ARTIFACT = HERE / "Artifacts" / "NewIMNative.xcframework"


def capture(args):
    return subprocess.check_output(args, text=True, timeout=30).strip()


def sqlite_archive(triple, sdk):
    sysroot = capture(["xcrun", "--sdk", sdk, "--show-sdk-path"])
    clang = capture(["xcrun", "--sdk", sdk, "--find", "clang"])
    compiler = capture([clang, "--version"])
    sdk_version = capture(["xcrun", "--sdk", sdk, "--show-sdk-version"])
    flags = ["-target", triple, "-isysroot", sysroot, *engine.LOCK["flags"]]
    key = hashlib.sha256(json.dumps([compiler, sdk_version, flags, engine.LOCK["archive_sha256"]]).encode()).hexdigest()
    directory = CACHE / "sqlite" / key
    archive = directory / "libsqlite3.a"
    if archive.is_file():
        if engine.digest(archive) != (directory / "archive.sha256").read_text():
            raise RuntimeError("iOS SQLite archive checksum mismatch")
        return directory

    directory.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="sqlite-", dir=directory.parent) as temp:
        stage = Path(temp) / "archive"
        stage.mkdir()
        obj = stage / "sqlite3.o"
        engine.command([clang, *flags, "-c", str(engine.SOURCE / "sqlite3.c"), "-o", str(obj)])
        engine.command(["xcrun", "--sdk", sdk, "ar", "crs", str(stage / archive.name), str(obj)])
        obj.unlink()
        (stage / "archive.sha256").write_text(engine.digest(stage / archive.name))
        (stage / "identity").write_text(engine.LOCK["source_id"] + "\n")
        stage.rename(directory)
    return directory


def native_archive(target, triple, sdk):
    compiler = sqlite_archive(triple, sdk)
    env = engine.cargo_environment(compiler)
    env["CARGO_TARGET_DIR"] = str(CACHE / "cargo")
    env["IPHONEOS_DEPLOYMENT_TARGET"] = MIN_IOS
    engine.command(
        ["cargo", "rustc", "-p", "newim-sdk-native", "--lib", "--release",
         "--locked", "--offline", "--target", target],
        cwd=ROOT, env=env,
    )
    return CACHE / "cargo" / target / "release" / "libnewim_native.a"


def verify(framework, sdk_version):
    with (framework / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("NewIMNativeSDKVersion") != sdk_version:
        raise RuntimeError("iOS XCFramework version differs from the Cargo lockfile")
    libraries = info["AvailableLibraries"]
    expected = {("", frozenset({"arm64"})), ("simulator", frozenset({"arm64", "x86_64"}))}
    found = set()
    for item in libraries:
        location = framework / item["LibraryIdentifier"]
        arch = frozenset(capture(["xcrun", "lipo", "-archs", str(location / item["LibraryPath"])]).split())
        if item["SupportedPlatform"] != "ios" or arch != frozenset(item["SupportedArchitectures"]):
            raise RuntimeError("iOS XCFramework platform or architecture mismatch")
        found.add((item.get("SupportedPlatformVariant", ""), arch))
        headers = location / item["HeadersPath"]
        if (headers / HEADER.name).read_bytes() != HEADER.read_bytes():
            raise RuntimeError("iOS XCFramework header mismatch")
    if len(libraries) != len(expected) or found != expected:
        raise RuntimeError("iOS XCFramework slices are incomplete")


def build():
    engine.verify_source()
    CACHE.mkdir(parents=True, exist_ok=True)
    ARTIFACT.parent.mkdir(parents=True, exist_ok=True)
    with (CACHE / "build.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        lockfile = ROOT / "Cargo.lock"
        lock_snapshot = lockfile.read_bytes()
        packages = tomllib.loads(lock_snapshot.decode("utf-8"))["package"]
        versions = [entry["version"] for entry in packages
                    if entry["name"] == "newim-sdk-native" and "source" not in entry]
        if len(versions) != 1:
            raise RuntimeError("Cargo lockfile does not identify one native SDK version")
        device, sim_arm, sim_intel = [native_archive(*target) for target in TARGETS]
        with tempfile.TemporaryDirectory(prefix="newim-ios-", dir=ARTIFACT.parent) as temp:
            stage = Path(temp)
            headers = stage / "Headers"
            headers.mkdir()
            shutil.copyfile(HEADER, headers / HEADER.name)
            (headers / "module.modulemap").write_text(
                'module NewIMNative {\n    header "newim_native.h"\n    export *\n}\n'
            )
            sim = stage / device.name
            engine.command(["xcrun", "lipo", "-create", str(sim_arm), str(sim_intel), "-output", str(sim)])
            framework = stage / ARTIFACT.name
            engine.command([
                "xcodebuild", "-create-xcframework",
                "-library", str(device), "-headers", str(headers),
                "-library", str(sim), "-headers", str(headers),
                "-output", str(framework),
            ])
            if lockfile.read_bytes() != lock_snapshot:
                raise RuntimeError("Cargo lockfile changed during the iOS build")
            plist = framework / "Info.plist"
            info = plistlib.loads(plist.read_bytes())
            # Keep package digests stable when Xcode emits slices in a different order.
            info["AvailableLibraries"].sort(key=lambda entry: entry["LibraryIdentifier"])
            info["NewIMNativeSDKVersion"] = versions[0]
            plist.write_bytes(plistlib.dumps(info))
            verify(framework, versions[0])
            previous = stage / "previous.xcframework"
            if ARTIFACT.exists():
                ARTIFACT.rename(previous)
            try:
                framework.rename(ARTIFACT)
            except OSError:
                if previous.exists():
                    previous.rename(ARTIFACT)
                raise
    print(f"verified {ARTIFACT}")


if __name__ == "__main__":
    build()
