"""Exercise the Flutter reference app on native emulators and the real TLS gateway."""
import argparse
import base64
from contextlib import contextmanager, ExitStack
import http.client
from importlib.util import module_from_spec, spec_from_file_location
import json
import os
from pathlib import Path
from queue import Empty, Queue
import select
import shlex
import socket
import ssl
import subprocess
import sys
import tempfile
from threading import Lock, Thread
import time
import uuid
from zipfile import ZipFile

from check import APP, APP_PUB_GET, ROOT, flutter
from prepare_native import prepare_android, prepare_ios

ANDROID_ID = "io.newim.reference_flutter"
IOS_ID = "io.newim.referenceFlutter"
CREDENTIALS = "newim-reference-credentials.json"
ANDROID_CREDENTIALS_READY = "NEWIM_FIXTURE_WAITING_FOR_CREDENTIALS"
GATEWAY_CREDENTIALS = ("initial", "renewal", "peer")
PAIRED_CREDENTIALS = ("android", "ios")
FRIEND_BOOTSTRAP_PAGE = "NEWIM_FRIENDS_BOOTSTRAP_PAGE"
FRIEND_BOOTSTRAP_REVISION = "NEWIM_FRIENDS_BOOTSTRAP_REVISION "
PAIRED_FRIEND_FIELDS = ("removePeer", "remarkPeer", "addedPeer", "pendingPeer", "addRequest", "pendingRequest")


def run(command, *, timeout=120, **options):
    return subprocess.run(command, check=True, timeout=timeout, **options)


def capture(command):
    return run(command, stdout=subprocess.PIPE, text=True).stdout.strip()


def flutter_command(*args):
    return [str(flutter()), "--no-version-check", "--suppress-analytics", *args]


def load_native(platform):
    variable = f"NEWIM_{platform.upper()}_SDK"
    directory = Path(os.environ.get(variable, ROOT / "sdk" / platform)).resolve()
    for name in ("gateway_fixture", "check"):
        if not (directory / f"{name}.py").is_file():
            raise RuntimeError(f"Set {variable} to the native SDK directory")
    # The Android and iOS scripts have sibling modules with the same names.
    siblings = ("build_native", "gateway_fixture")
    previous = {name: sys.modules.pop(name, None) for name in siblings}
    sys.path.insert(0, str(directory))
    try:
        spec = spec_from_file_location(f"{platform}_checks", directory / "check.py")
        native = module_from_spec(spec)
        spec.loader.exec_module(native)
        import gateway_fixture
        return directory, native, gateway_fixture
    finally:
        sys.path.remove(str(directory))
        for name, module in previous.items():
            sys.modules.pop(name, None)
            if module is not None:
                sys.modules[name] = module


@contextmanager
def seeded_gateway(platform, fixture, work, *, paired=None):
    if platform == "ios":
        database = fixture.gateway_database(fixture.Commands(work / "db"))
        suite, relay = "TestIOSGatewayBridge", fixture.TLSRelay
    else:
        database = fixture.gateway_database()
        suite, relay = "TestAndroidGatewayBridge", fixture.RelayServer
    channel = f"NEWIM_{platform.upper()}_FIXTURE_CHANNEL"
    credential_keys = GATEWAY_CREDENTIALS
    if paired:
        channel = f"NEWIM_FLUTTER_{paired.upper()}_FIXTURE_CHANNEL"
        suite = f"TestFlutter{paired.title()}Gateway"
        credential_keys = (*PAIRED_CREDENTIALS, "peer") if paired == "friends" else PAIRED_CREDENTIALS
    friend_fixture = [] if paired else ["-e", "NEWIM_FLUTTER_FRIEND_FIXTURE=1"]
    with database as db, subprocess.Popen(
        ["docker", "exec", "-i", "-e", f"{channel}=stdio", *friend_fixture,
         "-e", "NEWIM_GATEWAY_BINARY=/tmp/newim-gateway",
         "-e", "NEWIM_SERVER_BINARY=/tmp/newim-server", db.name,
         "/tmp/conversationsynchttp.test", "-test.run", "^" + suite + "$",
         "-test.count=1", "-test.timeout=510s" if paired else "-test.timeout=330s"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    ) as process:
        try:
            if not select.select([process.stdout], [], [], 60)[0]:
                raise RuntimeError("Gateway fixture startup timed out")
            try:
                settings = json.loads(process.stdout.readline(32_768))
                port = settings["port"]
                root = base64.b64decode(settings["root"], validate=True)
                if not isinstance(port, int) or not 0 < port < 65536 or not root:
                    raise ValueError
                required = ("account", "room", *credential_keys)
                if paired == "friends":
                    required += PAIRED_FRIEND_FIELDS
                for key in required:
                    if not isinstance(settings[key], str) or not settings[key]:
                        raise ValueError
                if not isinstance(settings["expires"], int) or settings["expires"] <= time.time():
                    raise ValueError
            except (ValueError, KeyError, TypeError):
                raise RuntimeError("Gateway fixture returned invalid settings") from None
            target = ["docker", "exec", "-i", db.name, f"/tmp/{platform}-relay", str(port)]
            yield settings, root, relay, target
            if paired:
                output, _ = process.communicate(b"DONE\n", timeout=30)
                lines = output.splitlines()
                if process.returncode or b"PASS" not in lines:
                    failed = next((line for line in lines if line.startswith(b"FAILED\t")), b"")
                    phase = failed.removeprefix(b"FAILED\t").decode("ascii", errors="ignore")
                    if phase not in {"startup", "devices", "draft", "message", "pin", "friends", "applications",
                                     "isolation", "redaction"}:
                        phase = "test timeout" if b"test timed out after" in output else "fixture exit"
                    raise RuntimeError(f"Paired {paired} gateway failed during {phase}")
                print(f"Paired {paired} gateway confirmed the final account state", flush=True)
        finally:
            # The single-device native suites wait for their own push scenario to finish.
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()


@contextmanager
def serve(relay):
    with relay:
        worker = Thread(target=relay.serve_forever, daemon=True)
        worker.start()
        try:
            yield relay.server_address[1]
        finally:
            relay.shutdown()
            worker.join(timeout=5)


def interruptible(relay, target):
    class ClientRelay(relay):
        def __init__(self):
            self.clients = set()
            self.lock = Lock()
            self.available = True
            super().__init__(target)

        def verify_request(self, request, address):
            with self.lock:
                if not self.available or not super().verify_request(request, address):
                    return False
                self.clients.add(request)
                return True

        def shutdown_request(self, request):
            with self.lock:
                self.clients.discard(request)
            super().shutdown_request(request)

        @contextmanager
        def disconnect(self, *, require_active=True):
            with self.lock:
                if require_active and not self.clients:
                    raise RuntimeError("No active client transport to disconnect")
                self.available = False
                for request in self.clients:
                    try:
                        request.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
            try:
                yield
            finally:
                with self.lock:
                    self.available = True

    return ClientRelay()


def send_peer(port, tls, settings, client_id):
    payload = json.dumps({"protocolVersion": 1, "kind": "send", "body": {
        "conversationId": settings["room"], "clientMsgId": client_id,
        "version": 1, "type": "text", "payload": {"text": "Flutter peer fixture"},
    }})
    connection = http.client.HTTPSConnection("127.0.0.1", port, context=tls, timeout=15)
    try:
        connection.request("POST", "/api/v1/messages", payload, {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + settings["peer"],
        })
        with connection.getresponse() as response:
            if response.status != 200:
                raise RuntimeError(f"Peer send failed with HTTP {response.status}")
            ack = json.loads(response.read(65_536))
        if ack.get("kind") != "send_ack" or ack.get("body", {}).get("clientMsgId") != client_id:
            raise RuntimeError("Peer send did not return its persisted ACK")
    finally:
        connection.close()


@contextmanager
def flutter_test(identifier, entry, defines, settings, environment, provision=None):
    if provision is not None:
        defines = dict(defines, ANDROID_FIXTURE="true")
    command = flutter_command("test", "--no-pub", "--no-uninstall", "-d", identifier,
                              f"integration_test/{entry}_session_test.dart",
                              *(f"--dart-define=NEWIM_TEST_{key}={value}" for key, value in defines.items()))
    with subprocess.Popen(command, cwd=APP, env=environment, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child, ExitStack() as fixture:
        output = Queue()

        def read_output():
            try:
                for line in child.stdout:
                    output.put(line)
            finally:
                output.put(None)

        def lines():
            deadline = time.monotonic() + 230
            provisioned = False
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("Flutter device scenario timed out")
                try:
                    line = output.get(timeout=remaining)
                except Empty:
                    raise RuntimeError("Flutter device scenario timed out") from None
                if line is None:
                    return
                for key in (*GATEWAY_CREDENTIALS, *PAIRED_CREDENTIALS):
                    token = settings.get(key)
                    if token:
                        line = line.replace(token, "[redacted]")
                print(line, end="", flush=True)
                line = line.strip()
                if provision is not None and line == ANDROID_CREDENTIALS_READY:
                    if provisioned:
                        raise RuntimeError("Android fixture requested credentials again")
                    fixture.enter_context(provision())
                    provisioned = True
                yield line

        Thread(target=read_output, daemon=True).start()
        try:
            yield child, lines()
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.kill()


def fixture_defines(platform, settings, origin, *unique_names):
    return {
        "ORIGIN": origin, "ACCOUNT": settings["account"], "CONVERSATION": settings["room"],
        "SEED": f"{platform}_initial",
        **{name: "flutter_" + uuid.uuid4().hex for name in unique_names},
    }


def deliver_android_sync_intent(device):
    process = [*device, "shell", "pidof", ANDROID_ID]
    before = capture(process)
    result = run(
        [*device, "shell", "am", "start", "-W", "--activity-single-top",
         "-n", f"{ANDROID_ID}/.MainActivity", "--es", "newim", "sync"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=20,
    )
    if not before or capture(process) != before or "intent has been delivered" not in result.stdout:
        raise RuntimeError(f"Android sync intent did not reach the running activity:\n{result.stdout}")
    print("Android sync intent delivered to the running activity", flush=True)


def run_scenario(identifier, device, platform, settings, origin, peer_port, transport, root, environment,
                 provision=None):
    tls = ssl.create_default_context(cadata=ssl.DER_cert_to_PEM_cert(root))
    names = ("OUTBOUND", "LIVE", "RECOVERED")
    expected = ["live", "recovered"]
    if platform == "android":
        names += ("NOTIFICATION",)
        expected.append("notification")
    expected.extend(("push_removed", "push_resumed"))
    defines = fixture_defines(platform, settings, origin, *names)
    with flutter_test(identifier, "gateway", defines, settings, environment, provision) as (child, lines):
        stages = []
        passed = False
        for line in lines:
            if line == "NEWIM_FIXTURE_LIVE" and not stages:
                send_peer(peer_port, tls, settings, defines["LIVE"])
                stages.append("live")
            elif line == "NEWIM_FIXTURE_RECOVER" and stages == ["live"]:
                with transport.disconnect():
                    send_peer(peer_port, tls, settings, defines["RECOVERED"])
                stages.append("recovered")
            elif line == "NEWIM_FIXTURE_NOTIFICATION" and platform == "android" and stages == ["live", "recovered"]:
                send_peer(peer_port, tls, settings, defines["NOTIFICATION"])
                deliver_android_sync_intent(device)
                stages.append("notification")
            elif line == "NEWIM_FIXTURE_PUSH_REMOVED":
                stages.append("push_removed")
            elif line == "NEWIM_FIXTURE_PUSH_RESUMED":
                stages.append("push_resumed")
            if "+1: All tests passed!" in line:
                passed = True
        if child.wait(timeout=10) or not passed or stages != expected:
            raise RuntimeError(f"{platform} Flutter TLS scenario failed")


def android_debug_resources(directory, root):
    raw = directory / "res/raw"
    xml = directory / "res/xml"
    raw.mkdir(parents=True)
    xml.mkdir()
    (raw / "newim_fixture_ca.der").write_bytes(root)
    (xml / "newim_fixture_network.xml").write_text("""<network-security-config>
    <base-config cleartextTrafficPermitted="false">
        <trust-anchors><certificates src="system" /></trust-anchors>
    </base-config>
    <debug-overrides>
        <trust-anchors><certificates src="@raw/newim_fixture_ca" /></trust-anchors>
    </debug-overrides>
</network-security-config>
""")
    (directory / "AndroidManifest.xml").write_text("""<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application android:networkSecurityConfig="@xml/newim_fixture_network" />
</manifest>
""")


@contextmanager
def credentials_on_device(platform, device, file_data, root, work, origin):
    env = os.environ.copy()
    if platform == "ios":
        sim = ["xcrun", "simctl"]
        ca = work / "root.cer"
        ca.write_bytes(root)
        run([*sim, "keychain", device, "add-root-cert", str(ca)])
        run([*sim, "install", device, str(APP / "build/ios/iphonesimulator/Runner.app")])
        data = Path(capture([*sim, "get_app_container", device, IOS_ID, "data"]))
        credentials = data / "Library/Application Support" / CREDENTIALS
        credentials.parent.mkdir(parents=True, exist_ok=True)
        handle = os.open(credentials, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(handle, "wb") as stream:
            stream.write(file_data)
        try:
            yield device, env, None
        finally:
            credentials.unlink(missing_ok=True)
    else:
        adb = device
        endpoint = "tcp:" + origin.rsplit(":", 1)[-1]
        run([*adb, "reverse", "--no-rebind", endpoint, endpoint])
        try:
            resources = work / "debug"
            android_debug_resources(resources, root)
            env["ORG_GRADLE_PROJECT_newimGatewayResources"] = str(resources)
            abi = capture([*adb, "shell", "getprop", "ro.product.cpu.abi"])
            if abi not in {"arm64-v8a", "x86_64"}:
                raise RuntimeError(f"Unsupported Android emulator CPU ABI: {abi}")

            @contextmanager
            def provision():
                apk = APP / "build/app/outputs/flutter-apk/app-debug.apk"
                with ZipFile(apk) as archive:
                    libraries = {name for name in archive.namelist()
                                 if name.startswith("lib/") and name.endswith(".so")}
                packaged_abis = {name.split("/")[1] for name in libraries}
                required = {f"lib/{abi}/libflutter.so", f"lib/{abi}/libnewim_jni.so"}
                if packaged_abis != {abi} or not required <= libraries:
                    raise RuntimeError(f"Android APK must contain Flutter and NewIM libraries for {abi} only")

                credentials = "files/" + CREDENTIALS
                # Publish the complete private file without replacing an existing one.
                script = (
                    "umask 077; mkdir -p files || exit 1; "
                    "tmp=$(mktemp files/.newim-fixture.XXXXXX) || exit 1; "
                    """trap 'rm -f "$tmp"' EXIT; """
                    f'cat >"$tmp" && mv -nT "$tmp" {credentials} && test ! -e "$tmp"'
                )
                write = f"run-as {ANDROID_ID} sh -c {shlex.quote(script)}"
                run([*adb, "shell", "-T", write], input=file_data, timeout=20)
                try:
                    yield
                finally:
                    run([*adb, "shell", "run-as", ANDROID_ID, "rm", "-f", credentials], timeout=20)

            yield adb[-1], env, provision
        finally:
            result = subprocess.run([*adb, "reverse", "--remove", endpoint],
                                    stderr=subprocess.PIPE, text=True, timeout=20)
            if result.returncode and result.stderr.strip() != f"adb: error: listener '{endpoint}' not found":
                print(result.stderr, end="", file=sys.stderr)
                result.check_returncode()


def check_device(platform, scenario=run_scenario):
    directory, native, fixture = load_native(platform)
    # Flutter stages the Swift package during pub get, including its native artifacts.
    if platform == "ios":
        prepare_ios(directory)
    else:
        prepare_android(directory)
    run(flutter_command(*APP_PUB_GET), cwd=APP)
    with ExitStack() as cleanup:
        if platform == "ios":
            run(flutter_command("build", "ios", "--simulator", "--debug", "--no-pub"), cwd=APP, timeout=360)
            device = cleanup.enter_context(native.iphone_simulator())
        else:
            device = native.emulator()
        work = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="newim-flutter-gateway-")))
        settings, root, relay, target = cleanup.enter_context(seeded_gateway(platform, fixture, work))
        transport = interruptible(relay, target)
        port = cleanup.enter_context(serve(transport))
        peer_port = cleanup.enter_context(serve(relay(target)))
        origin = f"https://127.0.0.1:{port}"
        file_data = json.dumps({"gateway": origin, "account": settings["account"],
                                "bearer": settings["initial"], "expires_at_ms": settings["expires"] * 1000,
                                "push_fixture": scenario is run_scenario}).encode()
        identifier, env, provision = cleanup.enter_context(
            credentials_on_device(platform, device, file_data, root, work, origin))
        scenario(identifier, device, platform, settings, origin, peer_port, transport, root, env, provision)


def prepare_paired():
    android_dir, android, fixture = load_native("android")
    ios_dir, ios, _ = load_native("ios")
    prepare_android(android_dir)
    prepare_ios(ios_dir)
    run(flutter_command(*APP_PUB_GET), cwd=APP)
    run(flutter_command("build", "ios", "--simulator", "--debug", "--no-pub"), cwd=APP, timeout=360)
    return android.emulator(), ios, fixture


def paired_credentials(platform, device, settings, origin, root, work):
    file_data = json.dumps({"gateway": origin, "account": settings["account"],
                            "bearer": settings[platform], "expires_at_ms": settings["expires"] * 1000}).encode()
    return credentials_on_device(platform, device, file_data, root, work, origin)


def check_paired_settings():
    from lifecycle_check import background, expect_marker, foreground

    android_device, ios, fixture = prepare_paired()
    with ExitStack() as cleanup:
        # Keep the simulator's cold start outside the gateway's validation window.
        ios_runtime = cleanup.enter_context(ExitStack())
        ios_device = ios_runtime.enter_context(ios.iphone_simulator())
        work = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="newim-flutter-settings-")))
        settings, root, relay, target = cleanup.enter_context(seeded_gateway("android", fixture, work, paired="settings"))
        port = cleanup.enter_context(serve(relay(target)))
        origin = f"https://127.0.0.1:{port}"
        tls = ssl.create_default_context(cadata=ssl.DER_cert_to_PEM_cert(root))

        def start_stage(host, stage):
            identifier, env, provision = host
            defines = {"ORIGIN": origin, "ACCOUNT": settings["account"],
                       "CONVERSATION": settings["room"], "PIN_CONVERSATION": settings["pinRoom"], "STAGE": stage,
                       "IOS_FOREGROUND_DRAFT": settings["iosForegroundDraft"],
                       "ANDROID_FOREGROUND_DRAFT": settings["androidForegroundDraft"],
                       "SENT_EDIT": settings["sentEdit"]}
            return flutter_test(identifier, "settings", defines, settings, env, provision)

        def finish_stage(child, lines, stage):
            output = set(lines)
            if child.wait(timeout=10) or f"NEWIM_SETTINGS_{stage.upper()}" not in output:
                raise RuntimeError(f"Paired settings stage failed: {stage}")

        def run_foreground_stage(host, stage, platform, device, version):
            with start_stage(host, stage) as (child, lines):
                expect_marker(lines, "SETTINGS_READY")
                background(platform, device)
                expect_marker(lines, "SETTINGS_PAUSED")
                if platform == "android":
                    # ProcessLifecycleOwner debounces activity stops during screen transitions.
                    time.sleep(1)
                patch_background_draft(port, tls, settings, platform, version)
                foreground(platform, device)
                finish_stage(child, lines, stage)

        android_host = cleanup.enter_context(paired_credentials("android", android_device, settings, origin, root, work))
        with start_stage(android_host, "android_write") as (child, lines):
            finish_stage(child, lines, "android_write")
        with paired_credentials("ios", ios_device, settings, origin, root, work) as ios_host:
            run_foreground_stage(ios_host, "ios_update", "ios", ios_device, "2")
        ios_runtime.close()
        run_foreground_stage(android_host, "android_reopen", "android", android_device, "4")


def patch_background_draft(port, tls, settings, platform, version):
    writer = "ios" if platform == "android" else "android"
    payload = json.dumps({"expectedVersion": version, "draft": settings[f"{platform}ForegroundDraft"]})
    connection = http.client.HTTPSConnection("127.0.0.1", port, context=tls, timeout=15)
    try:
        connection.request("PATCH", f"/api/v1/conversations/{settings['room']}/settings", payload, {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + settings[writer],
        })
        with connection.getresponse() as response:
            if response.status != 200:
                raise RuntimeError(f"Background draft update failed with HTTP {response.status}")
    finally:
        connection.close()


def apply_friend_bootstrap_changes(port, tls, settings, checkpoint):
    changes = (
        ("remove", {"peerId": settings["removePeer"]}),
        ("remark", {"peerId": settings["remarkPeer"], "remark": "bootstrap remark"}),
        ("applications/respond", {"applicantId": settings["addedPeer"], "requestId": settings["addRequest"],
                                  "decision": "accept"}),
    )
    connection = http.client.HTTPSConnection("127.0.0.1", port, context=tls, timeout=15)
    headers = {"Content-Type": "application/json", "Authorization": "Bearer " + settings["android"]}
    try:
        for path, payload in changes:
            connection.request("POST", "/api/v1/friends/" + path, json.dumps(payload), headers)
            with connection.getresponse() as response:
                if response.status != 200:
                    raise RuntimeError(f"Friend bootstrap update {path} failed with HTTP {response.status}")
                response.read(65_536)
    finally:
        connection.close()
    send_peer(port, tls, settings, checkpoint)


def check_paired_friends():
    android_device, ios, fixture = prepare_paired()
    # Start the simulator before issuing short-lived gateway credentials.
    with ExitStack() as cleanup:
        ios_runtime = cleanup.enter_context(ExitStack())
        ios_device = ios_runtime.enter_context(ios.iphone_simulator())
        work = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="newim-flutter-friends-")))
        settings, root, relay, target = cleanup.enter_context(seeded_gateway("android", fixture, work, paired="friends"))
        port = cleanup.enter_context(serve(relay(target)))
        origin = f"https://127.0.0.1:{port}"
        tls = ssl.create_default_context(cadata=ssl.DER_cert_to_PEM_cert(root))
        checkpoint = "flutter_friends_" + uuid.uuid4().hex
        defines = {"ORIGIN": origin, "ACCOUNT": settings["account"], "CONVERSATION": settings["room"],
                   "REMOVE_PEER": settings["removePeer"], "REMARK_PEER": settings["remarkPeer"],
                   "ADDED_PEER": settings["addedPeer"], "PENDING_PEER": settings["pendingPeer"],
                   "PENDING_REQUEST": settings["pendingRequest"], "CHECKPOINT": checkpoint}

        def run_stage(host, stage, bootstrap_revision=""):
            identifier, env, provision = host
            stage_defines = dict(defines, STAGE=stage, BOOTSTRAP_REVISION=bootstrap_revision)
            changed = False
            revision = ""
            output = set()
            with flutter_test(identifier, "friends", stage_defines, settings, env, provision) as (child, lines):
                for line in lines:
                    output.add(line)
                    if stage == "android_bootstrap" and line == FRIEND_BOOTSTRAP_PAGE:
                        if changed:
                            raise RuntimeError("Friend fixture requested bootstrap updates twice")
                        apply_friend_bootstrap_changes(port, tls, settings, checkpoint)
                        changed = True
                    if stage == "android_bootstrap" and line.startswith(FRIEND_BOOTSTRAP_REVISION):
                        revision = line.removeprefix(FRIEND_BOOTSTRAP_REVISION)
                if child.wait(timeout=10) or f"NEWIM_FRIENDS_{stage.upper()}" not in output:
                    raise RuntimeError(f"Paired friends stage failed: {stage}")
            return changed, revision

        android_host = cleanup.enter_context(
            paired_credentials("android", android_device, settings, origin, root, work),
        )
        changed, revision = run_stage(android_host, "android_bootstrap")
        if not changed or not revision.isascii() or not revision.isdecimal() or revision == "0":
            raise RuntimeError("Paired friends bootstrap did not commit the gateway changes")
        with paired_credentials("ios", ios_device, settings, origin, root, work) as ios_host:
            run_stage(ios_host, "ios_update", revision)
        ios_runtime.close()
        run_stage(android_host, "android_reopen", revision)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=["android", "ios", "settings", "friends"])
    parser.add_argument("--lifecycle", action="store_true")
    args = parser.parse_args()
    if args.platform in {"settings", "friends"}:
        if args.lifecycle:
            parser.error("--lifecycle requires android or ios")
        checks = {"settings": check_paired_settings, "friends": check_paired_friends}
        checks[args.platform]()
    elif args.lifecycle:
        from lifecycle_check import run_lifecycle
        check_device(args.platform, run_lifecycle)
    else:
        check_device(args.platform)
