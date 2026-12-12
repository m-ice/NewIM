"""Run the Android emulator against an isolated PostgreSQL-backed TLS gateway."""

import base64
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import select
import selectors
import socketserver
import subprocess
import sys
import tempfile
import threading
import uuid

from build_native import ROOT

sys.path.insert(0, str(ROOT / "infra" / "db"))
from gateway_suite import build
from migrate import migration_sql
from runtime import Commands, Database, image_identity


class RelayServer(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, command):
        self.command = command
        super().__init__(("127.0.0.1", 0), RelayConnection)


class RelayConnection(socketserver.BaseRequestHandler):
    def handle(self):
        with subprocess.Popen(self.server.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, bufsize=0) as process:
            try:
                self.request.settimeout(45)
                with selectors.DefaultSelector() as ready:
                    ready.register(self.request, selectors.EVENT_READ, True)
                    ready.register(process.stdout, selectors.EVENT_READ, False)
                    self.transfer(ready, process)
            except OSError:
                pass
            finally:
                stop(process)

    def transfer(self, ready, process):
        while pending := ready.select(timeout=45):
            for key, _ in pending:
                if key.data:
                    data = self.request.recv(65536)
                    if data:
                        remaining = memoryview(data)
                        while remaining:
                            remaining = remaining[process.stdin.write(remaining):]
                    else:
                        ready.unregister(self.request)
                        process.stdin.close()
                else:
                    data = process.stdout.read(65536)
                    if not data:
                        return
                    self.request.sendall(data)


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=4)


@contextmanager
def gateway_database():
    commands = Commands(ROOT / "build" / "android-gateway" / uuid.uuid4().hex)
    image, platform = image_identity(commands)
    env = dict(os.environ, CGO_ENABLED="0", GOOS="linux", GOARCH=platform.split("/")[1], GOTOOLCHAIN="local")
    with ExitStack() as cleanup:
        with tempfile.TemporaryDirectory(prefix="bin-", dir=commands.directory) as staging:
            compiled = Path(staging)
            suite = compiled / "conversationsynchttp.test"
            build(commands, ["go", "test", "-c", "-tags=integration", "-o", str(suite),
                             "./tests/integration/conversationsynchttp"], env, "android-gateway-fixture")
            paths = [suite]
            for name, source in [
                ("newim-gateway", "./server/cmd/newim-gateway"),
                ("newim-server", "./server/cmd/newim-server"),
                ("android-relay", "./sdk/android/testdata/relay"),
            ]:
                path = compiled / name
                build(commands, ["go", "build", "-o", str(path), source], env, "android-build-" + name)
                paths.append(path)
            db = cleanup.enter_context(Database(commands, image, platform))
            db.sql(migration_sql(22))
            for path in paths:
                commands.run(["docker", "cp", str(path), db.name + ":/tmp/" + path.name],
                             label="android-copy-" + path.name)
        commands.run(["docker", "exec", db.name, "chmod", "0755", *("/tmp/" + p.name for p in paths)],
                     label="android-allow-execution")
        yield db


def redact(data, settings):
    for name in ("initial", "renewal", "peer"):
        data = data.replace(settings[name].encode(), b"[redacted]")
    return data


@contextmanager
def gateway(database, adb):
    argv = ["docker", "exec", "-i", "-e", "NEWIM_ANDROID_FIXTURE_CHANNEL=stdio",
            "-e", "NEWIM_GATEWAY_BINARY=/tmp/newim-gateway", "-e", "NEWIM_SERVER_BINARY=/tmp/newim-server",
            database.name, "/tmp/conversationsynchttp.test", "-test.run", "^TestAndroidGatewayBridge$",
            "-test.count=1", "-test.timeout=420s"]
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        try:
            if not select.select([process.stdout], [], [], 60)[0]:
                raise RuntimeError("Android gateway fixture startup timed out")
            line = process.stdout.readline(32768)
            try:
                settings = json.loads(line)
                if not isinstance(settings.get("port"), int) or not 0 < settings["port"] < 65536:
                    raise ValueError
                if any(not isinstance(settings[k], str) or not settings[k] for k in ("root", "initial", "renewal", "peer")):
                    raise ValueError
            except (ValueError, KeyError, AttributeError):
                raise RuntimeError("Android gateway fixture did not supply its private configuration") from None
            relay_command = ["docker", "exec", "-i", database.name, "/tmp/android-relay", str(settings["port"])]
            with RelayServer(relay_command) as relay:
                thread = threading.Thread(target=relay.serve_forever, daemon=True)
                thread.start()
                try:
                    port = relay.server_address[1]
                    target = f"tcp:{port}"
                    subprocess.run([*adb, "reverse", "--no-rebind", target, target], check=True, timeout=15)
                    try:
                        settings["endpoint"] = f"https://127.0.0.1:{port}"
                        yield settings
                        output, _ = process.communicate(b"DONE\n", timeout=20)
                        clean = redact(output, settings)
                        if process.returncode or b"PASS" not in clean.splitlines():
                            print(clean.decode(errors="replace"), end="")
                            raise RuntimeError("Android gateway fixture verification failed")
                    finally:
                        subprocess.run([*adb, "reverse", "--remove", target], check=True, timeout=15)
                finally:
                    relay.shutdown()
                    thread.join(timeout=5)
        finally:
            stop(process)


def test_resources(directory, der):
    raw = directory / "raw"
    xml = directory / "xml"
    raw.mkdir()
    xml.mkdir()
    (raw / "newim_fixture_ca.der").write_bytes(base64.b64decode(der, validate=True))
    (xml / "newim_test_network.xml").write_text("""<network-security-config>
    <base-config cleartextTrafficPermitted="false">
        <trust-anchors><certificates src="system" /></trust-anchors>
    </base-config>
    <debug-overrides>
        <trust-anchors><certificates src="@raw/newim_fixture_ca" /></trust-anchors>
    </debug-overrides>
</network-security-config>
""")


def run_gateway(adb, install, run, *, verify_http_401=False):
    with tempfile.TemporaryDirectory(prefix="newim-android-fixture-") as temporary, gateway_database() as database:
        with gateway(database, adb) as settings:
            test_resources(Path(temporary), settings["root"])
            install(adb, f"-PnewimTestResources={temporary}")
            config = {key: settings[key] for key in ("endpoint", "account", "room", "initial", "renewal", "peer", "expires")}
            writer = "run-as io.newim.android.test sh -c 'umask 077; mkdir -p files; cat >files/newim-session-fixture.json'"
            scenarios = [("gateway-http-401", "NewIM Android verified send rejection stopped stale push")] if verify_http_401 else [
                ("gateway", "NewIM Android TLS gateway session and push passed"),
                ("push-reopen", "NewIM Android FCM opt-out survived process restart"),
            ]
            try:
                for mode, expected in scenarios:
                    subprocess.run([*adb, "exec-in", writer], input=json.dumps(config).encode(), check=True, timeout=15)
                    run(adb, mode, expected, clean=lambda output: redact(output, settings))
            finally:
                subprocess.run([*adb, "shell", "run-as", "io.newim.android.test", "rm", "-f",
                                "files/newim-session-fixture.json"], check=False, timeout=15)
    print("Android session, push and PostgreSQL gateway verification passed", flush=True)
