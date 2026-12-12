"""Compile, exercise and stage the iOS UTS entry with the existing Swift SDK."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import ssl
import subprocess
import sys
import tempfile
import time
import tomllib
import uuid

from check import HERE, ROOT, UTS, gateway_setup, package_files, path_setting, run, uts_compiler

IOS = UTS / "app-ios"
PROBE = HERE / "tests/ios"
BUNDLE = "io.newim.uniapp.iosprobe"
EXECUTABLE = "NewIMProbe"


def inputs():
    root = path_setting("NEWIM_IOS_SDK_ROOT", ROOT)
    module = root / "sdk/ios"
    swift = sorted((module / "Sources/NewIMIOS").glob("*.swift"))
    if not swift:
        raise RuntimeError("The iOS SDK Swift runtime is missing")
    framework = path_setting("NEWIM_IOS_XCFRAMEWORK", module / "Artifacts/NewIMNative.xcframework")
    descriptor = plistlib.loads((framework / "Info.plist").read_bytes())
    if "NewIMNativeSDKVersion" in descriptor:
        packages = tomllib.loads((root / "Cargo.lock").read_text())["package"]
        versions = [entry["version"] for entry in packages
                    if entry["name"] == "newim-sdk-native" and "source" not in entry]
        if len(versions) != 1:
            raise RuntimeError("Cargo lockfile must identify one native SDK version")
        if descriptor["NewIMNativeSDKVersion"] != versions[0]:
            raise RuntimeError("XCFramework SDK version differs from the Cargo lockfile")
    libraries = descriptor["AvailableLibraries"]
    actual = {(row["SupportedPlatform"], row.get("SupportedPlatformVariant"),
               frozenset(row["SupportedArchitectures"])) for row in libraries}
    required = {("ios", None, frozenset({"arm64"})), ("ios", "simulator", frozenset({"arm64", "x86_64"}))}
    if actual != required or len(libraries) != 2:
        raise RuntimeError("Use the iOS SDK XCFramework with both device and simulator slices")
    for row in libraries:
        identifier = "ios-arm64_x86_64-simulator" if row.get("SupportedPlatformVariant") else "ios-arm64"
        if (row["LibraryIdentifier"], row["LibraryPath"], row["HeadersPath"]) != (
                identifier, "libnewim_native.a", "Headers"):
            raise RuntimeError("The XCFramework layout differs from the iOS SDK")
    return root, swift, framework, libraries


def build(directory):
    _, sources, framework, libraries = inputs()
    simulator = next(row for row in libraries if row.get("SupportedPlatformVariant") == "simulator")
    slice_dir = framework / simulator["LibraryIdentifier"]
    architecture = os.uname().machine
    minimum = json.loads((IOS / "config.json").read_text())["deploymentTarget"]
    sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path", capture_output=True, text=True).stdout.strip()
    run("node", PROBE / "emit.cjs", uts_compiler(), UTS, directory)
    app = directory / "NewIMProbe.app"
    app.mkdir()
    run("xcrun", "--sdk", "iphonesimulator", "swiftc", "-swift-version", "5",
        "-target", f"{architecture}-apple-ios{minimum}-simulator", "-sdk", sdk,
        "-I", slice_dir / simulator["HeadersPath"], "-module-name", "NewIMUniAppProbe",
        "-o", app / EXECUTABLE, *sources, *sorted(IOS.glob("*.swift")), directory / "Bridge.swift",
        PROBE / "TestUTS.swift", PROBE / "AdapterCheck.swift", slice_dir / simulator["LibraryPath"])
    info = {"CFBundleExecutable": EXECUTABLE, "CFBundleIdentifier": BUNDLE, "CFBundleName": "NewIM Probe",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
            "CFBundleSupportedPlatforms": ["iPhoneSimulator"], "MinimumOSVersion": minimum,
            "UIDeviceFamily": [1], "LSRequiresIPhoneOS": True, "UILaunchScreen": {},
            "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False}}
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    run("codesign", "--sign", "-", app)
    return app


def contract():
    with tempfile.TemporaryDirectory(prefix="newim-uniapp-ios-") as temporary:
        build(Path(temporary))
    print("UTS iOS sources and generated Swift linked against the iOS SDK")


def simctl(*args, **options):
    return run("xcrun", "simctl", *args, **options)


def delete_simulator(device):
    try:
        simctl("shutdown", device, check=False, capture_output=True, timeout=40)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"Simulator shutdown failed: {error}", file=sys.stderr, flush=True)
        if isinstance(error, subprocess.TimeoutExpired):
            for output in (error.stdout, error.stderr):
                if output:
                    print(output.decode(errors="replace").rstrip(), file=sys.stderr, flush=True)
    finally:
        simctl("delete", device, timeout=60)


@contextmanager
def simulator():
    runtime = os.environ.get("NEWIM_IOS_RUNTIME")
    if not runtime:
        booted = json.loads(simctl("list", "devices", "booted", "-j", capture_output=True).stdout)["devices"]
        runtime = next((name for name, devices in booted.items()
                        if ".iOS-" in name and any(device["state"] == "Booted" for device in devices)), None)
        if not runtime:
            raise RuntimeError("Set NEWIM_IOS_RUNTIME or boot an iOS simulator to select its runtime")
    model = os.environ.get("NEWIM_IOS_DEVICE_TYPE", "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro")
    name = "NewIM uni-app " + uuid.uuid4().hex[:8]
    created = simctl("create", name, model, runtime, capture_output=True, text=True).stdout.strip()
    device = str(uuid.UUID(created)).upper()
    try:
        simctl("boot", device)
        simctl("bootstatus", device, "-b", timeout=120)
        yield device
    except BaseException as error:
        try:
            delete_simulator(device)
        except (OSError, subprocess.SubprocessError) as cleanup_error:
            error.add_note(f"Simulator cleanup failed for {device}: {cleanup_error}")
        raise
    else:
        delete_simulator(device)


def order():
    with tempfile.TemporaryDirectory(prefix="newim-uniapp-ios-order-") as temporary:
        directory = Path(temporary)
        app = build(directory)
        with simulator() as device, gateway_setup() as (pem, _, setup):
            root = directory / "fixture.cer"
            root.write_bytes(ssl.PEM_cert_to_DER_cert(pem))
            simctl("keychain", device, "add-root-cert", root)
            simctl("install", device, app)
            value = simctl("get_app_container", device, BUNDLE, "data", capture_output=True, text=True).stdout.strip()
            container = Path(value)
            if not container.is_absolute() or device not in container.parts:
                raise RuntimeError("Simulator returned an unexpected data container")
            documents = container / "Documents"
            documents.mkdir(exist_ok=True)
            configuration = documents / "newim-fixture.json"
            configuration.touch(mode=0o600, exist_ok=False)
            configuration.write_text(json.dumps(setup))
            simctl("launch", device, BUNDLE)
            result = documents / "newim-result.txt"
            deadline = time.monotonic() + 100
            while not result.exists() and time.monotonic() < deadline:
                time.sleep(0.2)
            if not result.exists():
                raise RuntimeError("The iOS probe did not write its result")
            summary = result.read_text().strip()
            for bearer in setup["first"]["bearer"], setup["second"]["bearer"], setup["peer"]:
                summary = summary.replace(bearer, "[redacted]")
            print(summary)
            if summary != "NewIM UTS iOS bridge order passed":
                raise RuntimeError("iOS bridge order probe failed")


def package():
    root, swift, framework, libraries = inputs()
    adapter = ("config.json", "index.uts", "CredentialRequests.swift", "NewIMUniApp.swift")
    entries = [(IOS / name, "app-ios/" + name) for name in adapter]
    entries.extend((source, "app-ios/" + source.name) for source in swift)
    prefix = Path("app-ios/Frameworks/NewIMNative.xcframework")
    entries.append((framework / "Info.plist", prefix / "Info.plist"))
    print("Input iOS SDK commit", run("git", "-C", root, "rev-parse", "HEAD", capture_output=True, text=True).stdout.strip())
    for row in libraries:
        library = Path(row["LibraryIdentifier"]) / row["LibraryPath"]
        headers = Path(row["LibraryIdentifier"]) / row["HeadersPath"]
        for relative in (library, headers / "module.modulemap", headers / "newim_native.h"):
            entries.append((framework / relative, prefix / relative))
        architectures = run("xcrun", "lipo", "-archs", framework / library, capture_output=True, text=True).stdout.split()
        if set(architectures) != set(row["SupportedArchitectures"]):
            raise RuntimeError("XCFramework archive architectures differ from Info.plist")
        print(library, hashlib.sha256((framework / library).read_bytes()).hexdigest())
    package_files("ios", entries)
