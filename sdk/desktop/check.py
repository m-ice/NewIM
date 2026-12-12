"""Check the desktop matrix, packaged C ABI or real TLS session."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile
import tomllib

from build import HERE, MSVC_TARGET, NATIVE, ROOT, SQLITE
from build import archive_path, file_identity, host_path, package, run, sdk_version, source_files
from build import verify_archive_target, verify_host_target


def matrix(*, native=False):
    data = json.loads((HERE / "matrix.json").read_text())
    expected = {arch + "-" + system for arch in ("aarch64", "x86_64")
                for system in ("apple-darwin", "unknown-linux-gnu")}
    rows = data["targets"]
    if len(rows) != 5 or {row["target"] for row in rows} != expected | {MSVC_TARGET}:
        raise RuntimeError("Incomplete desktop target matrix")
    for row in rows:
        if (row["builder"], row["package"]) != ("native", archive_path(row["target"])):
            raise RuntimeError(f"Invalid package description for {row['target']}")
    toolchain = tomllib.loads((ROOT / "rust-toolchain.toml").read_text())["toolchain"]
    docs = [HERE / "README.md", SQLITE / "README.md"]
    if native:
        data.pop("web", None)
    else:
        web = data["web"]
        if (web["target"] not in toolchain["targets"] or web["browsers"] != ["Chrome", "Firefox", "Safari"]
                or web["builder"] != "wasm" or web["entry"] != "sdk/web/src/client.mjs"
                or not (ROOT / web["entry"]).is_file()):
            raise RuntimeError("Incomplete browser target matrix")
        docs.append(ROOT / "sdk/web/README.md")
    abi = f"#define NEWIM_NATIVE_ABI_VERSION {data['abi']}u"
    if abi not in (NATIVE / "include/newim_native.h").read_text().splitlines():
        raise RuntimeError("Matrix ABI differs from the native header")
    for path in docs:
        if not path.is_file() or path.stat().st_size == 0:
            raise RuntimeError(f"Missing SDK documentation: {path.name}")
    lock = json.loads((SQLITE / "source-lock.json").read_text())
    if not re.fullmatch(r"[a-f0-9]{64}", lock["archive_sha256"]):
        raise RuntimeError("Missing SQLite source digest")
    return {**data, "rust": toolchain["channel"], "sqlite": lock["version"]}


def verify(directory):
    manifest = json.loads((directory / "manifest.json").read_text())
    info = matrix(native=True)
    target = manifest["target"]
    sources = source_files(target)
    files = {*sources, archive_path(target), host_path(target)}
    if (manifest["schema"] != 1 or manifest["abi"] != info["abi"] or set(manifest["files"]) != files
            or target not in {row["target"] for row in info["targets"]}):
        raise RuntimeError("Incompatible desktop package manifest")
    for name in sorted(files):
        path = directory / name
        if not path.is_file() or file_identity(path) != manifest["files"][name]:
            raise RuntimeError(f"Desktop package digest mismatch: {name}")
    for name, source in sources.items():
        if (directory / name).read_bytes() != source.read_bytes():
            raise RuntimeError(f"Desktop package differs from the source contract: {name}")
    if "sdk_version" in manifest and manifest["sdk_version"] != sdk_version(directory / "Cargo.lock"):
        raise RuntimeError("Desktop SDK version differs from the packaged Cargo lockfile")
    verify_archive_target(directory / archive_path(target), target)
    host = directory / host_path(target)
    verify_host_target(host, target)
    return host


def check_relay(host, account):
    too_long = b"SUBMIT\t" + b" " * (1024 * 1024 + 1)
    valid = b'SUBMIT\t{"nowMs":10,"event":{"type":"network_available"}}'
    traffic = (b"SUBMIT\t{\x00}\nNEXT\n" + too_long + b"\n" +
               too_long + b"\r\nREOPEN\r\n" + valid + b"\r\nQUIT\r\n")
    response = subprocess.run([str(host), "--relay", str(account), "desktop_relay_account"],
                              input=traffic, stdout=subprocess.PIPE, check=True, timeout=30)
    expected = [b"READY", b"SUBMIT\t1", b"NEXT\t4\t", b"SUBMIT\t1", b"SUBMIT\t1",
                b"READY", b"SUBMIT\t0", b"DONE"]
    if response.stdout.splitlines() != expected:
        raise RuntimeError("Desktop relay did not recover after invalid input")
    print("Desktop relay preserves command boundaries after invalid input")


def check(suite, supplied, *, native=False, wsl_distro=None):
    if suite == "matrix":
        if supplied is not None:
            verify(supplied)
        print(json.dumps(matrix(native=native), indent=2))
        return
    with tempfile.TemporaryDirectory(prefix="newim-desktop-check-") as temporary:
        work = Path(temporary).resolve()
        directory = supplied.resolve(strict=True) if supplied else package(work / "sdk")
        host = verify(directory)
        account = work / "abi-account"
        run([str(host), "--check", str(account), "desktop_abi_account"], timeout=30)
        check_relay(host, work / "会话")
        if suite == "session":
            from tls_check import run_session
            run_session(host, work, wsl_distro=wsl_distro)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=("matrix", "abi", "session"))
    parser.add_argument("--package", type=Path)
    parser.add_argument("--native", action="store_true", help="check only the native desktop matrix")
    parser.add_argument("--wsl-distro", help="use this WSL distribution's Docker Unix socket for the session")
    args = parser.parse_args()
    if args.native and args.suite != "matrix":
        parser.error("--native is only available with matrix")
    if args.wsl_distro is not None and args.suite != "session":
        parser.error("--wsl-distro is only available with session")
    try:
        check(args.suite, args.package, native=args.native, wsl_distro=args.wsl_distro)
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, AssertionError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Desktop check failed: {error}\n")


if __name__ == "__main__":
    main()
