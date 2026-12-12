"""Run the reference HAP against a private NewIM test gateway over HDC."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import uuid
from zipfile import BadZipFile, ZipFile

from device_fixture import gateway_fixture, PRIMARY, SECONDARY, ROOM, OTHER_ROOM

BUNDLE = "io.newim.harmonyreference"
FILES = "./data/storage/el2/base/files/"
HAP_FILES = ("module.json", "ets/modules.abc", "libs/arm64-v8a/libnewim_harmony.so")


class Device:
    def __init__(self, hdc):
        self.argv = [str(hdc)]
        listed = self.command("list", "targets")
        targets = [line for line in listed.splitlines() if re.fullmatch(r"[a-zA-Z0-9._:-]+", line)]
        selected = os.environ.get("NEWIM_HARMONY_TARGET")
        if not targets:
            raise RuntimeError("No connected HarmonyOS device. Start a simulator or connect a debug device.")
        if selected and selected not in targets:
            raise RuntimeError("NEWIM_HARMONY_TARGET is not connected")
        if not selected and len(targets) != 1:
            raise RuntimeError("Select one debug device in NEWIM_HARMONY_TARGET")
        self.argv.extend(["-t", selected or targets[0]])

    def command(self, *args, expected=None, timeout=15):
        step = " ".join(args[:2])
        try:
            result = subprocess.run([*self.argv, *args], stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, timeout=timeout, check=False)
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"HDC {step} timed out") from None
        output = result.stdout.decode("utf-8", errors="replace").strip()
        if result.returncode or (expected and expected.casefold() not in output.casefold()):
            raise RuntimeError(f"HDC {step} failed")
        return output

    def start(self):
        self.command("shell", "aa start -a ReferenceAbility -b " + BUNDLE,
                     expected="start ability successfully")

    def restart(self):
        self.command("shell", "aa force-stop " + BUNDLE, expected="force stop process successfully")
        self.start()

    def wait_files_dir(self):
        deadline = time.monotonic() + 12
        check = f"if test -d {FILES}; then echo NEWIM_SANDBOX_READY; fi"
        while time.monotonic() < deadline:
            try:
                output = self.command("shell", "-b", BUNDLE, check, timeout=3)
                if "NEWIM_SANDBOX_READY" in output.splitlines():
                    return
            except RuntimeError:
                pass
            time.sleep(0.2)
        raise RuntimeError("Reference HAP sandbox did not become available")

    def send_file(self, file):
        self.command("file", "send", "-b", BUNDLE, str(file), FILES + file.name,
                     expected="FileTransfer finish")

    def wait_phase(self, run, phase):
        deadline = time.monotonic() + 65
        report_path = FILES + "newim-gateway-result.json"
        command = f"if test -f {report_path}; then cat {report_path}; fi"
        while time.monotonic() < deadline:
            output = self.command("shell", "-b", BUNDLE, command)
            try:
                report = json.loads(output)
            except ValueError:
                report = {}
            if isinstance(report, dict) and report.get("run") == run:
                phases = report.get("phases", [])
                if not isinstance(phases, list):
                    raise RuntimeError("Reference HAP wrote an invalid gateway report")
                if "failed" in phases:
                    raise RuntimeError(f"Reference HAP reported failure before {phase}")
                if phase in phases:
                    print(f"Harmony device passed {phase}", flush=True)
                    return
            time.sleep(0.25)
        raise RuntimeError(f"Reference HAP did not reach {phase}")

    @contextmanager
    def install(self, hap):
        installed = self.command("shell", "bm dump -a")
        if "error:" in installed.casefold() or "[fail]" in installed.casefold():
            raise RuntimeError("HDC could not verify installed bundles")
        if BUNDLE in installed:
            raise RuntimeError("The reference bundle is already installed on this device")
        self.command("install", str(hap), expected="install bundle successfully", timeout=90)
        try:
            yield
        finally:
            self.command("uninstall", BUNDLE, expected="uninstall bundle successfully", timeout=35)

    @contextmanager
    def reverse(self, port):
        target = f"tcp:{port}"
        if target in self.command("fport", "ls"):
            raise RuntimeError("The selected HDC forwarding port is already in use")
        self.command("rport", target, target, expected="Forwardport result:OK")
        try:
            yield
        finally:
            self.command("fport", "rm", target, target, expected="Remove forward ruler success")


def reference_package(dist, *, emulator=False):
    candidate = (dist / "newim-reference.hap").resolve()
    if not candidate.is_file():
        raise RuntimeError("Build the reference HAP with check.py package")
    selected = candidate
    if not emulator:
        provided = os.environ.get("NEWIM_HARMONY_SIGNED_HAP")
        if not provided or not Path(provided).is_file():
            raise RuntimeError("Set NEWIM_HARMONY_SIGNED_HAP to the debug-signed reference HAP")
        selected = Path(provided).resolve()
        if selected == candidate:
            raise RuntimeError("Keep a separate debug-signed copy of the reference HAP")

    try:
        with ZipFile(selected) as install:
            if not set(HAP_FILES).issubset(install.namelist()):
                raise RuntimeError("The reference HAP is missing a required file")
            app = json.loads(install.read("module.json"))["app"]
            if app["bundleName"] != BUNDLE or app.get("debug") is not True:
                raise RuntimeError("The HAP is not the reference debug bundle")
            if not emulator:
                with ZipFile(candidate) as original:
                    if any(install.read(name) != original.read(name) for name in HAP_FILES):
                        raise RuntimeError("The signed HAP does not match the built reference payload")
    except (BadZipFile, KeyError, TypeError, ValueError):
        raise RuntimeError("The reference HAP is invalid") from None
    return selected


def write_session(device, directory, fixture, mode):
    origin = f"https://127.0.0.1:{fixture.device.port}"
    run = uuid.uuid4().hex
    test = {"run": run, "mode": mode}
    if mode == "reopen":
        test["next"] = {**fixture.credentials[SECONDARY], "origin": origin, "conversationId": OTHER_ROOM}
    settings = {**fixture.credentials[PRIMARY], "origin": origin, "conversationId": ROOM, "gatewayCheck": test}
    config = directory / "newim-reference-session.json"
    config.touch(mode=0o600)
    config.write_text(json.dumps(settings))
    device.send_file(config)
    return run


def run(hdc, dist):
    device = Device(hdc)
    emulator = (not os.environ.get("NEWIM_HARMONY_SIGNED_HAP") and
                device.command("shell", "param get const.product.model") == "emulator")
    hap = reference_package(dist, emulator=emulator)
    digest = hashlib.sha256(hap.read_bytes()).hexdigest()
    with (gateway_fixture() as fixture, device.install(hap), device.reverse(fixture.device.port),
          tempfile.TemporaryDirectory(prefix="newim-harmony-device-") as temp):
        directory = Path(temp)
        device.start()
        device.wait_files_dir()
        certificate = directory / "newim-reference-ca.pem"
        certificate.write_text(fixture.pem)
        device.send_file(certificate)
        first = write_session(device, directory, fixture, "live")
        device.restart()

        device.wait_phase(first, "friends_written")
        fixture.check_device_friend()
        device.wait_phase(first, "settings_written")
        fixture.check_device_draft()
        device.wait_phase(first, "ack")
        fixture.check_device_commit()
        fixture.send(ROOM, "harmony_received")
        device.wait_phase(first, "received")

        fixture.device.set_enabled(False)
        fixture.write_other_device_draft("1")
        fixture.write_other_device_remark()
        fixture.send(ROOM, "harmony_recovered")
        fixture.device.set_enabled(True)
        device.wait_phase(first, "recovered")

        second = write_session(device, directory, fixture, "reopen")
        device.restart()
        device.wait_phase(second, "settings_reopened")
        device.wait_phase(second, "reopened")
        device.wait_phase(second, "friends_reopened")
        device.wait_phase(second, "isolated")
        device.wait_phase(second, "friends_isolated")
    if emulator:
        print("Harmony emulator gateway passed. HAP SHA-256", digest, flush=True)
    else:
        print("Harmony device gateway passed. Signed HAP SHA-256", digest, flush=True)
