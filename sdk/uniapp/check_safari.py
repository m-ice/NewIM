"""Run both compiled H5 hosts in a disposable iOS Safari simulator."""

import base64
from contextlib import contextmanager
import hashlib
from http.client import HTTPSConnection
import json
import os
from pathlib import Path
import platform
import plistlib
from secrets import token_hex
import shutil
import ssl
import subprocess
from tempfile import TemporaryDirectory
import time
from urllib.parse import urlsplit
from uuid import UUID

from check import run
from check_h5 import HOSTS, PROBE, compile_host, digest, web_inputs
from safari_fixture import browser_fixture

DEFAULT_RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
APP_ID = "io.newim.fixture.safariopener"
APP_NAME = "NewIMSafariOpener"
CHECKS = ["account proof", "stale credentials", "live delivery", "gateway recovery", "persisted reopen", "logout"]


def capture(*args, **options):
    return run(*args, stdout=subprocess.PIPE, **options).stdout


def select_iphone(inventory, runtime):
    runtimes = {item["identifier"]: item["version"] for item in inventory["runtimes"]
                if item["platform"] == "iOS" and item["isAvailable"]}
    if runtime not in runtimes:
        raise RuntimeError(f"Unavailable iOS simulator runtime: {runtime}")
    models = {item["identifier"] for item in inventory["devicetypes"] if item["name"].startswith("iPhone ")}
    for device in inventory["devices"].get(runtime, ()):
        if device["isAvailable"] and device.get("deviceTypeIdentifier") in models:
            return runtimes[runtime], device["deviceTypeIdentifier"]
    raise RuntimeError(f"No available iPhone simulator for {runtime}")


@contextmanager
def simulator():
    inventory = json.loads(capture("xcrun", "simctl", "list", "--json"))
    runtime = os.environ.get("NEWIM_IOS_RUNTIME") or DEFAULT_RUNTIME
    version, model = select_iphone(inventory, runtime)
    name = "NewIM H5 Safari " + token_hex(6)
    try:
        identifier = capture("xcrun", "simctl", "create", name, model, runtime, text=True, timeout=40).strip()
        device = str(UUID(identifier)).upper()
    except (subprocess.SubprocessError, ValueError):
        devices = json.loads(capture("xcrun", "simctl", "list", "devices", "--json"))["devices"]
        matches = [item["udid"] for item in devices.get(runtime, ()) if item["name"] == name]
        if len(matches) == 1:
            run("xcrun", "simctl", "delete", matches[0], timeout=60)
        raise
    try:
        print("Starting Safari simulator", runtime, model, flush=True)
        run("xcrun", "simctl", "boot", device, timeout=60)
        status = capture("xcrun", "simctl", "bootstatus", device, "-b", text=True, timeout=420)
        if "Finished" not in [line.strip() for line in status.splitlines()]:
            raise RuntimeError("Safari fixture simulator did not finish starting")
        print("Disposable Safari simulator iOS", version, flush=True)
        yield device, version
    finally:
        run("xcrun", "simctl", "delete", device, timeout=60)
        print("Disposable Safari simulator deleted", flush=True)


def install_opener(work, device, version):
    app = work / (APP_NAME + ".app")
    app.mkdir()
    metadata = {
        "CFBundleIdentifier": APP_ID, "CFBundleExecutable": APP_NAME, "CFBundleName": APP_NAME,
        "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
        "MinimumOSVersion": version, "LSRequiresIPhoneOS": True,
        "CFBundleSupportedPlatforms": ["iPhoneSimulator"], "UIDeviceFamily": [1],
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [{
                "UISceneConfigurationName": "Opener", "UISceneDelegateClassName": APP_NAME + ".OpenerScene",
            }]},
        },
    }
    (app / "Info.plist").write_bytes(plistlib.dumps(metadata))
    sdk = capture("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path", text=True, timeout=15).strip()
    run("xcrun", "--sdk", "iphonesimulator", "swiftc", "-sdk", sdk,
        "-target", f"{platform.machine()}-apple-ios{version}-simulator", "-parse-as-library",
        "-module-name", APP_NAME, PROBE / "SafariOpener.swift", "-o", app / APP_NAME, timeout=90)
    run("codesign", "--force", "--sign", "-", app, timeout=30)
    run("xcrun", "simctl", "install", device, app, timeout=120)
    # Warm the newly installed app before the fixture issues short-lived credentials.
    run("xcrun", "simctl", "launch", device, APP_ID, timeout=90)


def trust_fixture(device, origin, fixture, work):
    address = urlsplit(origin)
    if address.scheme != "https" or address.hostname != "127.0.0.1" or address.port is None:
        raise RuntimeError("Unexpected Safari fixture origin")
    cert = ssl.get_server_certificate((address.hostname, address.port), timeout=8)
    public_key = capture("openssl", "x509", "-pubkey", "-noout", input=cert.encode(), timeout=8)
    public_der = capture("openssl", "pkey", "-pubin", "-outform", "DER", input=public_key, timeout=8)
    pin = base64.b64encode(hashlib.sha256(public_der).digest()).decode()
    if pin != fixture["spki"]:
        raise RuntimeError("Safari fixture TLS key mismatch")
    root = work / "fixture.cer"
    root.write_bytes(ssl.PEM_cert_to_DER_cert(fixture["ca"]))
    run("xcrun", "simctl", "keychain", device, "add-root-cert", root, timeout=30)
    return ssl.create_default_context(cadata=fixture["ca"])


def read_report(device, origin, route, tls):
    address = urlsplit(origin)
    connection = HTTPSConnection(address.hostname, address.port, context=tls, timeout=8)
    opener = None
    try:
        connection.request("GET", route + "/result")
        with connection.getresponse() as response:
            if response.status != 204:
                raise RuntimeError("Unexpected initial Safari fixture result")
        opener = subprocess.Popen(
            ["xcrun", "simctl", "launch", "--terminate-running-process", device, APP_ID, origin],
        )
        deadline = time.monotonic() + 110
        while time.monotonic() < deadline:
            if opener.poll() not in (None, 0):
                raise RuntimeError("iOS did not start the Safari fixture opener")
            try:
                connection.request("GET", route + "/result")
                with connection.getresponse() as response:
                    if response.status == 200:
                        return json.loads(response.read(8192))
                    if response.status != 204:
                        raise RuntimeError("Unexpected Safari fixture result status")
            except TimeoutError:
                connection.close()
            time.sleep(1)
    finally:
        connection.close()
        if opener is not None and opener.poll() is None:
            opener.terminate()
            try:
                opener.wait(timeout=5)
            except subprocess.TimeoutExpired:
                opener.kill()
                opener.wait(timeout=5)
    raise RuntimeError("No result from the Safari H5 host")


def verify_report(report, origin, flavor):
    if not isinstance(report, dict):
        raise RuntimeError(f"{flavor} Safari returned an invalid report")
    completed = report.get("checks")
    if (not isinstance(completed, list)
            or completed != CHECKS[:len(completed)]):
        raise RuntimeError(f"{flavor} Safari returned unexpected check names")
    if report.get("error") or completed != CHECKS:
        phase = CHECKS[len(completed)] if len(completed) < len(CHECKS) else "report"
        raise RuntimeError(f"{flavor} Safari failed at {phase}")
    agent = report.get("agent", "")
    if (report.get("secure") is not True or report.get("origin") != origin
            or not isinstance(agent, str) or len(agent) > 256 or not agent.isprintable()
            or "(iPhone;" not in agent or "Safari/" not in agent):
        raise RuntimeError(f"{flavor} did not run in a trusted iPhone Safari origin")
    for label in completed:
        print(f"PASS iOS Safari {flavor} {label}", flush=True)
    print("Safari browser", agent, flush=True)


def order():
    inputs = web_inputs()
    with TemporaryDirectory(prefix="newim-uni-h5-safari-") as scratch, simulator() as (device, version):
        work = Path(scratch)
        install_opener(work, device, version)
        for flavor in HOSTS:
            case = work / flavor
            host = case / "host"
            host.mkdir(parents=True)
            assets = compile_host(host, flavor, inputs)
            route = "/fixture/safari-" + token_hex(16)
            module = assets / route.lstrip("/") / "safari.mjs"
            module.parent.mkdir(parents=True)
            shutil.copyfile(PROBE / "safari.mjs", module)
            index = assets / "index.html"
            html = index.read_text()
            if html.count("</body>") != 1:
                raise RuntimeError(f"Unexpected {flavor} H5 document")
            print(flavor, "compiled H5 index SHA-256", digest(index), flush=True)
            index.write_text(html.replace("</body>", f'<script type="module" src="{route}/safari.mjs"></script></body>'))
            with browser_fixture(case / "fixture", assets, route) as (origin, fixture):
                tls = trust_fixture(device, origin, fixture, case)
                verify_report(read_report(device, origin, route, tls), origin, flavor)
