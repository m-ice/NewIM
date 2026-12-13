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
from uuid import UUID, uuid4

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


def recover_simulator(name, model, runtime, existing):
    # CoreSimulator can finish creating the device even if simctl loses the reply.
    devices = json.loads(capture(["xcrun", "simctl", "list", "devices", "--json"]))["devices"]
    matches = [item["udid"] for item in devices.get(runtime, ())
               if item.get("name") == name and item.get("deviceTypeIdentifier") == model]
    if len(matches) != 1:
        return None
    identifier = str(UUID(matches[0])).upper()
    return identifier if identifier not in existing else None


def delete_simulator(identifier):
    run(["xcrun", "simctl", "delete", identifier], timeout=60)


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
    existing = {item["udid"].upper() for devices in inventory["devices"].values() for item in devices}
    name = "NewIM SDK Tests " + uuid4().hex
    model = phones[0]["deviceTypeIdentifier"]
    create = ["xcrun", "simctl", "create", name, model, runtime["identifier"]]
    identifier = None
    try:
        created = str(UUID(capture(create, timeout=90))).upper()
        if created in existing:
            raise RuntimeError("simctl returned an existing simulator")
        identifier = created
        yield identifier
    except BaseException as error:
        try:
            if identifier is None:
                identifier = recover_simulator(name, model, runtime["identifier"], existing)
            if identifier:
                delete_simulator(identifier)
            else:
                error.add_note(f"No unique new simulator found for {name}")
        except Exception as cleanup:
            error.add_note(f"Simulator cleanup failed for {identifier or name}: {cleanup}")
        raise
    else:
        delete_simulator(identifier)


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
