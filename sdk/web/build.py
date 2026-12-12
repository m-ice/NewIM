"""Build the browser WASM from the repository's verified SQLite source."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
TARGET = ROOT / "target/web-sdk"
COPIED_TREES = ("sdk/web/src", "sdk/web/licenses", "third_party/licenses")


def build_wasm():
    tools = tomllib.loads((ROOT / "rust-toolchain.toml").read_text())["toolchain"]
    for name in ("rustc", "cargo"):
        version = subprocess.check_output([name, "--version"], cwd=ROOT, text=True, timeout=15)
        if version.split()[1] != tools["channel"]:
            raise RuntimeError(f"{name} must use the repository toolchain {tools['channel']}")
    sqlite = runpy.run_path(str(ROOT / "sdk/storage/sqlite/engine.py"))
    sqlite["verify_source"]()
    env = dict(os.environ, CARGO_TARGET_DIR=str(TARGET),
               SQLITE_WASM_RS_SOURCE_DIR=str(sqlite["SOURCE"]), SQLITE_WASM_RS_FLAGS="-DSQLITE_DQS=0")
    subprocess.run(["cargo", "build", "--manifest-path", str(HERE / "wasm/Cargo.toml"),
                    "--target", "wasm32-unknown-unknown", "--release", "--locked", "--offline"],
                   cwd=ROOT, env=env, check=True, timeout=180)
    return TARGET / "wasm32-unknown-unknown/release/newim_web.wasm"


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
        if git("ls-files", "--others", "--ignored", "--exclude-standard", "--", *COPIED_TREES):
            return None
        return revision
    except (FileNotFoundError, subprocess.CalledProcessError):
        return None


def package(destination):
    destination = destination.absolute()
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    lockfile = HERE / "wasm/Cargo.lock"
    lock = lockfile.read_text(encoding="utf-8")
    packages = tomllib.loads(lock)["package"]
    versions = [entry["version"] for entry in packages
                if entry["name"] == "newim-sdk-web" and "source" not in entry]
    if len(versions) != 1:
        raise RuntimeError("Web Cargo lockfile does not identify one Web SDK version")
    revision = source_commit()
    wasm = build_wasm()
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".newim-web-", dir=destination.parent) as work:
        stage = Path(work) / "package"
        web = stage / "sdk/web"
        for name in COPIED_TREES:
            ignore = shutil.ignore_patterns(".gitattributes") if name == "sdk/web/licenses" else None
            shutil.copytree(ROOT / name, stage / name, ignore=ignore)
        shutil.copyfile(wasm, web / "src/newim_web.wasm")
        for name in ("README.md", "THIRD_PARTY_NOTICES.md"):
            shutil.copyfile(HERE / name, web / name)
        shutil.copyfile(ROOT / "THIRD_PARTY_NOTICES.md", stage / "THIRD_PARTY_NOTICES.md")
        for name in ("sdk/web/wasm/Cargo.lock", "sdk/storage/sqlite/source-lock.json", "specs/sdk/native-abi.md"):
            target = stage / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, target)
        if (web / "wasm/Cargo.lock").read_text(encoding="utf-8") != lock:
            raise RuntimeError("Cargo lockfile changed during the Web build")
        if revision is not None and source_commit(Path(work)) != revision:
            raise RuntimeError("Source changed during the Web build")
        files = {}
        for path in sorted(stage.rglob("*")):
            if path.is_file():
                data = path.read_bytes()
                files[path.relative_to(stage).as_posix()] = {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        manifest = {
            "schema": 1, "source_commit": revision, "sdk_version": versions[0],
            "entry": "sdk/web/src/client.mjs",
            "target": "wasm32-unknown-unknown", "files": files,
        }
        (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        stage.rename(destination)
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package", type=Path)
    args = parser.parse_args()
    try:
        print(package(args.package) if args.package else build_wasm())
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"Web SDK build failed: {error}")
