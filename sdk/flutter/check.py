#!/usr/bin/env python3
"""Run the Flutter facade and reference app checks."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
APP = ROOT / "apps" / "reference-flutter"


def flutter() -> Path:
    binary = os.environ.get("NEWIM_FLUTTER") or shutil.which("flutter")
    if binary:
        return Path(binary).resolve()
    prepared = ROOT / "target/newim-flutter-tools/flutter/bin/flutter"
    if prepared.is_file():
        return prepared
    raise RuntimeError("Set NEWIM_FLUTTER to the Flutter SDK executable")


def run(directory, *argv):
    subprocess.run([str(flutter()), "--no-version-check", "--suppress-analytics", *argv],
                   cwd=directory, check=True, timeout=300)


def contract():
    run(HERE, "pub", "get")
    run(HERE, "analyze", "--no-pub", "lib", "test")
    run(HERE, "test", "--no-pub", "test/channel_test.dart")


def resolve_app_dependencies():
    run(APP, "pub", "get", "--enforce-lockfile")


def store():
    resolve_app_dependencies()
    run(APP, "analyze", "--no-pub", "lib", "test", "integration_test")
    run(APP, "test", "--no-pub", "test/conversation_store_test.dart", "test/reference_lifecycle_test.dart",
        "test/friend_store_test.dart")


def run_devices(*platforms, options=()):
    for platform in platforms:
        subprocess.run([sys.executable, "-B", str(HERE / "device_check.py"), platform, *options],
                       cwd=ROOT, check=True, timeout=900)


def devices():
    run_devices("android", "ios", "settings")


def lifecycle():
    resolve_app_dependencies()
    run(APP, "test", "--no-pub", "test/reference_lifecycle_test.dart")
    run_devices("android", "ios", options=("--lifecycle",))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    checks = {"contract": contract, "store": store, "devices": devices, "lifecycle": lifecycle}
    parser.add_argument("check", choices=checks)
    checks[parser.parse_args().check]()


if __name__ == "__main__":
    main()
