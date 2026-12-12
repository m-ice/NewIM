#!/usr/bin/env python3
"""Build and verify the Android SDK distribution."""

import argparse
from io import BytesIO
import os
from pathlib import Path
import re
import subprocess
import tempfile
from zipfile import ZipFile

import build_native

HERE = Path(__file__).resolve().parent
MACHINES = {"arm64-v8a": "AArch64", "x86_64": "Advanced Micro Devices X86-64"}
JNI_PREFIX = "Java_io_newim_android_NativeBridge_"
JNI_METHODS = {"nativeAbiVersion", "closeOnExecFlag", "nativeOpen", "nativeSubmit", "nativeNext", "nativeClose"}
SDK_METADATA = "META-INF/newim-android-sdk.properties"


def inspect_library(abi, library, readelf):
    headers = subprocess.check_output(
        [str(readelf), "--file-header", "--program-headers", "--dynamic", "--dyn-syms", "--wide", str(library)],
        text=True,
    )
    machine = re.search(r"^\s*Machine:\s*(.+)$", headers, flags=re.MULTILINE)
    if machine is None or machine[1] != MACHINES[abi]:
        raise RuntimeError(f"{abi}: unexpected ELF architecture")
    loads = [line.split() for line in headers.splitlines() if line.lstrip().startswith("LOAD ")]
    if not loads or any(int(row[-1], 16) < 16384 or
                        (int(row[1], 16) - int(row[2], 16)) % 16384 for row in loads):
        raise RuntimeError(f"{abi}: ELF load segments require 16 KiB alignment")
    symbols = set(re.findall(rf"\b{JNI_PREFIX}(\w+)$", headers, flags=re.MULTILINE))
    if symbols != JNI_METHODS:
        raise RuntimeError(f"{abi}: unexpected JNI exports {sorted(symbols)}")
    if re.search(r"\(NEEDED\).*\[libsqlite", headers, flags=re.IGNORECASE):
        raise RuntimeError(f"{abi}: SQLite must be linked statically")
    source = build_native.engine.LOCK["source_id"].encode() + b"\0"
    if source not in library.read_bytes():
        raise RuntimeError(f"{abi}: locked SQLite source identity missing")
    print(f"{abi}: verified JNI exports, locked SQLite and 16 KiB load alignment")


def package():
    build_native.engine.verify_source()
    readelf = build_native.ndk_tools() / "llvm-readelf"
    versions = re.findall(r"^newimSdkVersion=(\S+)$", (HERE / "gradle.properties").read_text(), re.M)
    if len(versions) != 1:
        raise RuntimeError("Declare one Android SDK version in gradle.properties")
    subprocess.run(["./gradlew", "--no-daemon", "assembleRelease"], cwd=HERE, check=True)
    path = HERE / "build/outputs/aar/newim-android-release.aar"
    with ZipFile(path) as aar, tempfile.TemporaryDirectory(prefix="newim-aar-") as directory:
        names = {f"jni/{abi}/{build_native.LIBRARY}" for abi in build_native.TARGETS}
        if names != {entry for entry in aar.namelist() if entry.startswith("jni/") and entry.endswith(".so")}:
            raise RuntimeError("unexpected AAR native libraries")
        with ZipFile(BytesIO(aar.read("classes.jar"))) as classes:
            required = {
                f"io/newim/android/{name}.class"
                for name in ("NativeBridge", "NewIMSession", "NewIMException", "NewIMNotifications")
            }
            if not required.issubset(classes.namelist()):
                raise RuntimeError("NewIM session or JNI entry class missing from AAR")
            if (SDK_METADATA not in classes.namelist() or
                    classes.read(SDK_METADATA) != f"sdk_version={versions[0]}\n".encode()):
                raise RuntimeError("AAR SDK version differs from gradle.properties")
        if b"io.newim.android.NativeBridge" not in aar.read("proguard.txt"):
            raise RuntimeError("JNI names are unprotected in minified consumers")
        library = Path(directory) / build_native.LIBRARY
        for abi in build_native.TARGETS:
            library.write_bytes(aar.read(f"jni/{abi}/{build_native.LIBRARY}"))
            inspect_library(abi, library, readelf)
    print(path)


def emulator():
    adb = str(build_native.android_sdk() / "platform-tools" / "adb")
    serial = os.environ.get("ANDROID_SERIAL")
    if serial is None:
        devices = subprocess.check_output([adb, "devices"], text=True).splitlines()[1:]
        emulators = [
            line.split()[0] for line in devices
            if line.startswith("emulator-") and line.split()[1:] == ["device"]
        ]
        if len(emulators) != 1:
            raise RuntimeError("Start one Android emulator or set ANDROID_SERIAL")
        serial = emulators[0]
    command = [adb, "-s", serial]
    emulated = subprocess.check_output([*command, "shell", "getprop", "ro.kernel.qemu"], text=True).strip()
    if emulated != "1":
        raise RuntimeError("Lifecycle and network checks require a dedicated Android emulator")
    return command


def install_tests(adb, *options):
    subprocess.run(["./gradlew", "--no-daemon", *options, "assembleDebugAndroidTest"], cwd=HERE, check=True)
    apk = HERE / "build/outputs/apk/androidTest/debug/newim-android-debug-androidTest.apk"
    subprocess.run([*adb, "install", "-r", "-t", str(apk)], check=True)

def run_test(adb, mode, expected, *, clean=lambda output: output):
    runner = "io.newim.android.test/io.newim.android.LifecycleInstrumentation"
    result = subprocess.check_output(
        [*adb, "shell", "am", "instrument", "-w", "-r", "-e", "mode", mode, runner], timeout=170
    )
    print(clean(result).decode(errors="replace"), end="")
    if b"INSTRUMENTATION_CODE: -1" not in result or expected.encode() not in result:
        raise RuntimeError(f"Android {mode} instrumentation failed")


def lifecycle():
    adb = emulator()
    install_tests(adb)
    run_test(adb, "lifecycle", "NewIM Android lifecycle and native storage passed")


def interop():
    adb = emulator()
    install_tests(adb)
    run_test(adb, "interop", "NewIM Android Java and Kotlin session APIs passed")


def push():
    adb = emulator()
    install_tests(adb)
    run_test(adb, "push", "NewIM Android push storage and notification markers passed")
    from gateway_fixture import run_gateway
    run_gateway(adb, install_tests, run_test, verify_http_401=True)


def gateway():
    from gateway_fixture import run_gateway
    run_gateway(emulator(), install_tests, run_test)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    checks = {"package": package, "lifecycle": lifecycle, "interop": interop, "push": push, "gateway": gateway}
    parser.add_argument("check", choices=checks)
    checks[parser.parse_args().check]()


if __name__ == "__main__":
    main()
