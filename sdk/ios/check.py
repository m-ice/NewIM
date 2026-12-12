#!/usr/bin/env python3
"""Run the iOS package checks against Xcode and a disposable iPhone simulator."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from uuid import UUID

from build_native import CACHE, HERE, build

TESTS = {
    "lifecycle": ["NativeBridgeTests", "LifecycleTests", "SessionTests"],
    "push": ["PushTests"],
    "audio": ["AudioSessionTests"],
}


def run(args, *, timeout):
    print("+", " ".join(str(value) for value in args), flush=True)
    subprocess.run(args, cwd=HERE, check=True, timeout=timeout)


def capture(args, *, timeout=30):
    return subprocess.check_output(args, cwd=HERE, text=True, timeout=timeout).strip()


def wait_for_simulator(identifier):
    args = ["xcrun", "simctl", "bootstatus", identifier, "-b"]
    print("+", " ".join(args), flush=True)
    try:
        status = capture(args, timeout=420)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        status = error.stdout
        if isinstance(status, bytes):
            status = status.decode(errors="replace")
        if status:
            print(status.rstrip(), flush=True)
        raise
    print(status, flush=True)
    # simctl can exit successfully after reporting a terminal migration failure.
    terminal = re.findall(r"\bStatus=(-?\d+),\s*isTerminal=YES\b", status)
    if terminal:
        ready = terminal[-1] in ("-1", "4294967295")
    else:
        ready = "Finished" in (line.strip() for line in status.splitlines())
    if not ready:
        raise RuntimeError("The iPhone simulator did not finish starting")


@contextmanager
def create_iphone_simulator():
    inventory = json.loads(capture(["xcrun", "simctl", "list", "--json"]))
    requested = os.environ.get("NEWIM_IOS_SIMULATOR_RUNTIME")
    runtimes = sorted(
        (value for value in inventory["runtimes"] if value["platform"] == "iOS" and value["isAvailable"]
         and (not requested or value["identifier"] == requested)),
        key=lambda value: tuple(int(i) for i in value["version"].split(".")),
        reverse=True,
    )
    known_types = {item["identifier"] for item in inventory["devicetypes"] if item["name"].startswith("iPhone ")}
    for runtime in runtimes:
        phones = [item for item in inventory["devices"].get(runtime["identifier"], [])
                  if item.get("isAvailable") and item.get("deviceTypeIdentifier") in known_types]
        if phones:
            break
    else:
        if requested:
            raise RuntimeError(f"No available iPhone simulator for NEWIM_IOS_SIMULATOR_RUNTIME={requested}")
        raise RuntimeError("Install an iPhone simulator and iOS runtime in Xcode")
    create = ["xcrun", "simctl", "create", "NewIM SDK Tests",
              phones[0]["deviceTypeIdentifier"], runtime["identifier"]]
    identifier = str(UUID(capture(create, timeout=90))).upper()
    try:
        yield identifier
    finally:
        run(["xcrun", "simctl", "delete", identifier], timeout=60)


def boot_simulator(identifier):
    run(["xcrun", "simctl", "boot", identifier], timeout=60)
    wait_for_simulator(identifier)


@contextmanager
def iphone_simulator():
    with create_iphone_simulator() as identifier:
        boot_simulator(identifier)
        yield identifier


def test(mode, xcode):
    with iphone_simulator() as identifier, tempfile.TemporaryDirectory(prefix="result-", dir=CACHE) as temp:
        result = Path(temp) / "NewIMIOS.xcresult"
        run(
            [*xcode, "-destination", "id=" + identifier, "-parallel-testing-enabled", "NO",
             "-resultBundlePath", str(result),
             *["-only-testing:NewIMIOSTests/" + test for test in TESTS[mode]], "test"],
            timeout=360,
        )
        output = json.loads(capture(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
        if output.get("passedTests", 0) < len(TESTS[mode]) or output.get("failedTests", 0):
            raise RuntimeError("The selected iOS test suites did not execute successfully")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("check", choices=["package", "gateway", *TESTS])
    args = parser.parse_args()
    build()
    xcode = ["xcodebuild", "-scheme", "NewIMIOS", "-derivedDataPath", str(CACHE / "swift"),
             "-disableAutomaticPackageResolution", "CODE_SIGNING_ALLOWED=NO"]
    if args.check == "package":
        run([*xcode, "-destination", "generic/platform=iOS", "build"], timeout=240)
    elif args.check == "gateway":
        from gateway_fixture import run_gateway
        with create_iphone_simulator() as identifier:
            run([*xcode, "-destination", "id=" + identifier, "build-for-testing"], timeout=360)
            boot_simulator(identifier)
            run_gateway(identifier, run)
    else:
        test(args.check, xcode)


if __name__ == "__main__":
    main()
