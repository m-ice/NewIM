#!/usr/bin/env python3
"""Build and verify the NewIM HarmonyOS SDK and its separate consumer."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from zipfile import ZipFile

from licenses import copy_notices

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
DIST = ROOT / "target" / "newim-harmony" / "dist"
LIBRARY = "libnewim_harmony.so"
ABI = "arm64-v8a"
RUST_TARGET = "aarch64-unknown-linux-ohos"
SDK_VERSION = "6.1.0.105"
MIN_API = 23
SDK_API = 23
DEV_ECO = Path("/Applications/DevEco-Studio.app/Contents")
TRANSPORT = HERE / "transport" / "Cargo.toml"

sys.path.insert(0, str(HERE.parent / "storage" / "sqlite"))
import engine


def command(argv, cwd=ROOT, *, env=None, **options):
    argv = list(map(str, argv))
    print("+", shlex.join(argv), flush=True)
    return subprocess.run(argv, cwd=cwd, env=env, check=True, timeout=300, **options)


class Toolchain:
    def __init__(self):
        self.home = Path(os.environ.get("NEWIM_DEVECO_HOME", DEV_ECO)).resolve()
        self.sdk = self.home / "sdk"
        self.ndk = self.sdk / "default" / "openharmony" / "native"
        self.llvm = self.ndk / "llvm" / "bin"
        self.cmake = self.ndk / "build-tools" / "cmake" / "bin"
        self.node = self.home / "tools" / "node"
        self.ohpm = self.home / "tools" / "ohpm" / "bin" / "ohpm"
        self.hvigor = self.home / "tools" / "hvigor" / "bin" / "hvigorw"
        self.env = dict(os.environ, DEVECO_SDK_HOME=str(self.sdk), NODE_HOME=str(self.node))
        self.env["PATH"] = os.pathsep.join(map(str, (self.node / "bin", self.ohpm.parent, os.environ["PATH"])))

    def verify(self):
        sdk = json.loads((self.ndk / "oh-uni-package.json").read_text())
        if sdk["version"] != SDK_VERSION or sdk["apiVersion"] != str(SDK_API):
            raise RuntimeError(f"Use HarmonyOS SDK {SDK_VERSION} (API {SDK_API})")
        with tempfile.TemporaryDirectory(prefix="newim-harmony-tools-") as work:
            for binary, required in ((self.hvigor, "6.23.5"), (self.ohpm, "6.1.1.830")):
                result = command([binary, "--version"], cwd=work, env=self.env, capture_output=True, text=True)
                actual = result.stdout.strip()
                if actual != required:
                    raise RuntimeError(f"Use {binary.name} {required}, found {actual}")

    def assemble(self, project, task, module):
        command([self.ohpm, "install"], cwd=project, env=self.env)
        command([
            self.hvigor, task, "--mode", "module", "-p", f"module={module}@default",
            "-p", "product=default", "-p", "buildMode=debug", "--no-daemon",
        ], cwd=project, env=self.env)


def build_native(tools, work):
    engine.verify_source()
    sqlite = work / "sqlite"
    sqlite.mkdir()
    command([
        tools.llvm / "clang", f"--target=aarch64-linux-ohos{MIN_API}.0.0",
        f"--sysroot={tools.ndk / 'sysroot'}", *engine.LOCK["flags"], "-c",
        engine.SOURCE / "sqlite3.c", "-o", sqlite / "sqlite3.o",
    ])
    command([tools.llvm / "llvm-ar", "crs", sqlite / "libsqlite3.a", sqlite / "sqlite3.o"])
    (sqlite / "identity").write_text(engine.LOCK["source_id"] + "\n")

    env = {k: v for k, v in tools.env.items() if not k.startswith(("SQLITE3_", "SQLCIPHER_", "LIBSQLITE3_"))}
    env.update(
        SQLITE3_INCLUDE_DIR=str(engine.SOURCE), SQLITE3_LIB_DIR=str(sqlite),
        SQLITE3_STATIC="1", SQLITE3_NO_PKG_CONFIG="1", NEWIM_SQLITE_ENGINE=str(sqlite),
        CARGO_TARGET_DIR=str(ROOT / "target" / "newim-harmony" / "cargo"),
    )
    command([
        "cargo", "build", "--locked", "--offline", "-p", "newim-sdk-native", "--lib",
        "--release", "--target", RUST_TARGET,
    ], env=env)
    archive = Path(env["CARGO_TARGET_DIR"]) / RUST_TARGET / "release" / "libnewim_native.a"
    transport, _ = build_transport(tools, work, target=RUST_TARGET)
    build = work / "native"
    cmake = tools.cmake / "cmake"
    command([
        cmake, "-S", HERE / "native", "-B", build, "-G", "Ninja",
        f"-DCMAKE_MAKE_PROGRAM={tools.cmake / 'ninja'}",
        f"-DCMAKE_TOOLCHAIN_FILE={tools.ndk / 'build' / 'cmake' / 'ohos.toolchain.cmake'}",
        "-DCMAKE_BUILD_TYPE=Release", f"-DOHOS_ARCH={ABI}", "-DOHOS_STL=none",
        f"-DOHOS_SDK_NATIVE_PLATFORM=ohos-{MIN_API}", f"-DNEWIM_NATIVE_ARCHIVE={archive}",
        f"-DNEWIM_WSS_ARCHIVE={transport}",
    ])
    command([cmake, "--build", build])
    return build / LIBRARY


def build_transport(tools, work, *, target=None):
    output = ROOT / "target" / "newim-harmony" / "transport"
    env = dict(tools.env, CARGO_TARGET_DIR=str(output))
    argv = ["cargo", "rustc", "--locked", "--offline", "--manifest-path", TRANSPORT, "--lib"]
    if target:
        wrapper = work / "ohos-clang"
        clang = [tools.llvm / "clang", f"--target=aarch64-linux-ohos{MIN_API}.0.0",
                 f"--sysroot={tools.ndk / 'sysroot'}"]
        wrapper.write_text("#!/bin/sh\nexec " + shlex.join(map(str, clang)) + ' "$@"\n')
        wrapper.chmod(0o700)
        env.update(CC_aarch64_unknown_linux_ohos=str(wrapper),
                   AR_aarch64_unknown_linux_ohos=str(tools.llvm / "llvm-ar"),
                   CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=str(wrapper))
        argv.extend(["--target", target, "--release"])
        output = output / target / "release"
    else:
        output = output / "debug"
    result = command([*argv, "--", "--print", "native-static-libs"], env=env, capture_output=True, text=True)
    print(result.stderr, end="", flush=True)
    flags = re.findall(r"^note: native-static-libs: (.+)$", result.stderr, re.M)
    if len(flags) != 1:
        raise RuntimeError("Harmony transport linker flags are missing")
    return output / "libnewim_harmony_transport.a", shlex.split(flags[0])


def prepare_project(root, module, source):
    shutil.copytree(HERE / "project", root)
    shutil.copytree(source, root / module)
    profile = {
        "app": {
            "signingConfigs": [],
            "products": [{
                "name": "default", "compatibleSdkVersion": f"6.1.0({MIN_API})",
                "targetSdkVersion": f"6.1.0({SDK_API})", "runtimeOS": "HarmonyOS",
                "buildOption": {"strictMode": {"useNormalizedOHMUrl": True}},
            }],
            "buildModeSet": [{"name": "debug"}, {"name": "release"}],
        },
        "modules": [{"name": module, "srcPath": f"./{module}"}],
    }
    (root / "build-profile.json5").write_text(json.dumps(profile, indent=2) + "\n")


def inspect_elf(library, tools):
    report = command(
        [tools.llvm / "llvm-readelf", "--file-header", "--dynamic", "--wide", library],
        capture_output=True, text=True,
    ).stdout
    dependencies = set(re.findall(r"\(NEEDED\).*?\[(.*?)\]", report))
    if not re.search(r"^\s*Machine:\s*AArch64\s*$", report, re.M):
        raise RuntimeError("Harmony SDK library must be ARM64")
    if dependencies != {"libace_napi.z.so", "libc.so"}:
        raise RuntimeError(f"Unexpected Harmony SDK ELF dependencies: {sorted(dependencies)}")
    if engine.LOCK["source_id"].encode() + b"\0" not in library.read_bytes():
        raise RuntimeError("Locked SQLite source identity is missing from the Harmony library")


def inspect_archives(har, hap, tools, work):
    har_binary = f"package/libs/{ABI}/{LIBRARY}"
    declarations = "package/src/main/cpp/types/libnewim_harmony/Index.d.ts"
    hap_binary = f"libs/{ABI}/{LIBRARY}"
    inspect = work / "inspect"
    inspect.mkdir()
    library = inspect / LIBRARY
    har_notices = "package/src/main/resources/rawfile/newim-licenses"
    hap_notices = "resources/rawfile/newim-licenses"
    required_notices = {
        ("rand-0.10.4", "COPYRIGHT"),
        ("rand_core-0.10.1", "COPYRIGHT"),
        ("ring-0.17.14", "LICENSE-BoringSSL"),
        ("ring-0.17.14", "src/polyfill/once_cell/LICENSE-MIT"),
        ("ring-0.17.14", "third_party/fiat/LICENSE"),
    }
    with tarfile.open(har) as package:
        names = package.getnames()
        expected = {"package/Index.d.ets", "package/ets/modules.abc", declarations, har_binary}
        missing = expected.difference(names)
        libraries = [name for name in names if name.endswith(".so")]
        if missing or libraries != [har_binary]:
            raise RuntimeError(f"HAR missing {sorted(missing)}; native libraries: {libraries}")
        metadata = json.load(package.extractfile("package/oh-package.json5"))
        if (metadata["name"] != "@newim/harmony" or metadata["types"] != "Index.d.ets" or
                not metadata["metadata"]["byteCodeHar"]):
            raise RuntimeError("Unexpected bytecode HAR package entry")
        har_native = package.extractfile(har_binary).read()
        library.write_bytes(har_native)
        har_notice = package.extractfile(f"{har_notices}/index.json").read()
        notices = {(crate, file): digest for crate, item in json.loads(har_notice).items()
                   for file, digest in item["files"].items()}
        if not required_notices.issubset(notices):
            raise RuntimeError("HAR is missing required upstream copyright or license files")
        for (crate, file), digest in notices.items():
            contents = package.extractfile(f"{har_notices}/{crate}/{file}").read()
            if hashlib.sha256(contents).hexdigest() != digest:
                raise RuntimeError(f"HAR has an incorrect upstream notice for {crate}/{file}")
    inspect_elf(library, tools)
    with ZipFile(hap) as application:
        names = application.namelist()
        libraries = [name for name in names if name.endswith(".so")]
        if libraries != [hap_binary]:
            raise RuntimeError(f"Unexpected reference HAP native libraries: {libraries}")
        if "ets/modules.abc" not in names:
            raise RuntimeError("Reference HAP is missing compiled ArkTS")
        if application.read(hap_binary) != har_native:
            raise RuntimeError("Reference HAP native library differs from the HAR")
        if application.read(f"{hap_notices}/index.json") != har_notice:
            raise RuntimeError("The reference HAP is missing the HAR dependency notices")
        for (crate, file), digest in notices.items():
            contents = application.read(f"{hap_notices}/{crate}/{file}")
            if hashlib.sha256(contents).hexdigest() != digest:
                raise RuntimeError(f"HAP has an incorrect upstream notice for {crate}/{file}")


def package(tools):
    with tempfile.TemporaryDirectory(prefix="newim-harmony-") as temp:
        work = Path(temp).resolve()
        native = build_native(tools, work)
        library = work / "library"
        prepare_project(library, "newim", HERE / "library")
        libs = library / "newim" / "libs" / ABI
        libs.mkdir(parents=True)
        shutil.copyfile(native, libs / LIBRARY)
        notices = library / "newim" / "src" / "main" / "resources" / "rawfile" / "newim-licenses"
        copy_notices(command, ROOT, RUST_TARGET, [ROOT / "Cargo.toml", TRANSPORT], notices)
        tools.assemble(library, "assembleHar", "newim")
        har = library / "newim" / "build" / "default" / "outputs" / "default" / "newim.har"

        consumer = work / "consumer"
        prepare_project(consumer, "entry", HERE / "example" / "entry")
        artifacts = consumer / "artifacts"
        artifacts.mkdir()
        shutil.copyfile(har, artifacts / "newim.har")
        tools.assemble(consumer, "assembleHap", "entry")
        outputs = consumer / "entry" / "build" / "default" / "outputs" / "default"
        hap, = outputs.glob("*-unsigned.hap")
        inspect_archives(har, hap, tools, work)

        DIST.mkdir(parents=True, exist_ok=True)
        for source, destination in ((har, DIST / "newim.har"), (hap, DIST / "newim-reference.hap")):
            shutil.copyfile(source, destination)
            print(destination, engine.digest(destination), flush=True)


def contract(tools):
    command([sys.executable, "-B", engine.__file__, "build"], env=tools.env)
    with tempfile.TemporaryDirectory(prefix="newim-harmony-contract-") as temp:
        env = dict(tools.env, CARGO_TARGET_DIR=str(ROOT / "target"))
        result = command([
            sys.executable, "-B", engine.__file__, "run", "cargo", "rustc",
            "--locked", "--offline", "-p", "newim-sdk-native", "--lib", "--", "--print", "native-static-libs",
        ], env=env, capture_output=True, text=True)
        flags = re.findall(r"^note: native-static-libs: (.+)$", result.stderr, re.M)
        if len(flags) != 1:
            raise RuntimeError("Rust native SDK linker flags are missing")
        test_env = dict(tools.env, CARGO_TARGET_DIR=str(ROOT / "target" / "newim-harmony" / "transport"))
        command(["cargo", "test", "--locked", "--offline", "--manifest-path", TRANSPORT], env=test_env)
        transport, native_flags = build_transport(tools, Path(temp))
        addon = Path(temp) / "newim_harmony.node"
        command([
            "cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-DNEWIM_NODE_HOST",
            "-bundle", "-undefined", "dynamic_lookup", "-I", tools.node / "include" / "node",
            "-I", ROOT / "sdk" / "native" / "include", HERE / "native" / "bridge.c",
            ROOT / "target" / "debug" / "libnewim_native.a", transport,
            *dict.fromkeys(shlex.split(flags[0]) + native_flags), "-o", addon,
        ])
        command([tools.node / "bin" / "node", HERE / "native" / "check.cjs", addon])
        fixture = Path(temp) / "session-fixture"
        command(["go", "build", "-o", fixture, "./sdk/harmony/native/sessionfixture"],
                env=dict(tools.env, GOTOOLCHAIN="local"))
        compiler = (tools.sdk / "default" / "openharmony" / "ets" / "build-tools" /
                    "ets-loader" / "node_modules" / "typescript")
        session = HERE / "library" / "src" / "main" / "ets" / "SessionRuntime.ets"
        command([tools.node / "bin" / "node", HERE / "native" / "session_check.cjs",
                 addon, fixture, session, compiler])
    command(["make", "native-sdk-bridge-integration"])
    package(tools)


def gateway(tools):
    from device_gateway import run
    hdc = tools.sdk / "default" / "openharmony" / "toolchains" / "hdc"
    try:
        run(hdc, DIST)
    except (OSError, RuntimeError) as error:
        raise SystemExit(str(error)) from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    checks = {"contract": contract, "package": package, "gateway": gateway}
    parser.add_argument("check", choices=checks)
    check = parser.parse_args().check
    tools = Toolchain()
    tools.verify()
    checks[check](tools)


if __name__ == "__main__":
    main()
