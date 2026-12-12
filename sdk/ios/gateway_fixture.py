"""Connect a disposable iOS simulator to the real, network-isolated gateway fixture."""

import base64
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import plistlib
import select
import selectors
import socketserver
import subprocess
import sys
import tempfile
import threading
import uuid

from build_native import CACHE, HERE, ROOT

sys.path.insert(0, str(ROOT / "infra" / "db"))
from gateway_suite import build
from migrate import migration_sql
from runtime import Commands, Database, image_identity


class TLSRelay(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, command):
        self.command = command
        super().__init__(("127.0.0.1", 0), ConnectionRelay)


class ConnectionRelay(socketserver.BaseRequestHandler):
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
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        process.kill()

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


@contextmanager
def gateway_database(commands):
    image, platform = image_identity(commands)
    env = dict(os.environ, CGO_ENABLED="0", GOOS="linux", GOARCH=platform.split("/")[1], GOTOOLCHAIN="local")
    binaries = {"newim-gateway": "./server/cmd/newim-gateway", "newim-server": "./server/cmd/newim-server",
                "ios-relay": "./sdk/ios/testdata/relay"}
    with ExitStack() as stack:
        with tempfile.TemporaryDirectory(prefix="bin-", dir=commands.directory) as staging:
            directory = Path(staging)
            suite = directory / "conversationsynchttp.test"
            build(commands, ["go", "test", "-c", "-tags=integration", "-o", str(suite),
                             "./tests/integration/conversationsynchttp"], env, "ios-gateway-fixture")
            for name, source in binaries.items():
                build(commands, ["go", "build", "-o", str(directory / name), source], env, "ios-build-" + name)
            names = (suite.name, *binaries)
            db = stack.enter_context(Database(commands, image, platform))
            db.sql(migration_sql(22))
            for name in names:
                commands.run(["docker", "cp", str(directory / name), db.name + ":/tmp/" + name],
                             timeout=120, label="ios-copy-" + name)
        commands.run(["docker", "exec", db.name, "chmod", "0755", *("/tmp/" + name for name in names)],
                     label="ios-allow-execution")
        yield db


@contextmanager
def bridge(database):
    argv = ["docker", "exec", "-i", "-e", "NEWIM_IOS_FIXTURE_CHANNEL=stdio",
            "-e", "NEWIM_GATEWAY_BINARY=/tmp/newim-gateway",
            "-e", "NEWIM_SERVER_BINARY=/tmp/newim-server", database.name,
            "/tmp/conversationsynchttp.test", "-test.run", "^TestIOSGatewayBridge$",
            "-test.count=1", "-test.timeout=330s"]
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as process:
        try:
            if not select.select([process.stdout], [], [], 50)[0]:
                raise RuntimeError("iOS gateway fixture startup timed out")
            line = process.stdout.readline(32768)
            try:
                settings = json.loads(line)
                if not isinstance(settings.get("port"), int) or not 0 < settings["port"] <= 65535:
                    raise ValueError
                if any(not isinstance(settings[k], str) or not settings[k] for k in ("root", "initial", "renewal", "peer")):
                    raise ValueError
            except (ValueError, KeyError, AttributeError):
                raise RuntimeError("iOS gateway fixture did not return its private configuration") from None

            relay = TLSRelay(["docker", "exec", "-i", database.name, "/tmp/ios-relay", str(settings["port"])])
            forwarding = threading.Thread(target=relay.serve_forever, daemon=True)
            forwarding.start()
            try:
                settings["endpoint"] = "https://127.0.0.1:" + str(relay.server_address[1])
                yield settings
                result, _ = process.communicate(b"DONE\n", timeout=25)
                clean = redact(result, settings)
                if process.returncode or b"PASS" not in clean.splitlines():
                    print(clean.decode(errors="replace"), end="")
                    raise RuntimeError("iOS gateway fixture verification failed")
            finally:
                relay.shutdown()
                relay.server_close()
                forwarding.join(timeout=5)
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()


def redact(data, settings):
    for name in ("initial", "renewal", "peer"):
        data = data.replace(settings[name].encode(), b"[redacted]")
    return data


def configure_run(template, destination, settings):
    def rebase(value):
        if isinstance(value, str):
            return value.replace("__TESTROOT__", str(template.parent))
        if isinstance(value, list):
            return [rebase(item) for item in value]
        if isinstance(value, dict):
            return {key: rebase(item) for key, item in value.items()}
        return value

    with template.open("rb") as stream:
        data = rebase(plistlib.load(stream))
    environment = {"NEWIM_IOS_FIXTURE": json.dumps({key: settings[key] for key in
                   ("endpoint", "account", "room", "initial", "renewal", "peer", "expires")})}
    targets = [target for entry in data.get("TestConfigurations", [])
               for target in entry.get("TestTargets", []) if target.get("BlueprintName") == "NewIMIOSTests"]
    if len(targets) != 1:
        raise RuntimeError("missing iOS Swift package test target")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    with destination.open("wb") as stream:
        plistlib.dump(data, stream)


def run_gateway(identifier, run):
    products = CACHE / "swift" / "Build" / "Products"
    sdk_version = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"],
                                          text=True, timeout=15).strip()
    plans = list(products.glob("NewIMIOS*_iphonesimulator" + sdk_version + "-*.xctestrun"))
    if len(plans) != 1:
        raise RuntimeError("expected one simulator test plan")
    commands = Commands(ROOT / "build" / "ios-gateway" / uuid.uuid4().hex)
    with tempfile.TemporaryDirectory(prefix="ios-gateway-") as temp, gateway_database(commands) as db, bridge(db) as settings:
        directory = Path(temp)
        root = directory / "root.cer"
        root.write_bytes(base64.b64decode(settings["root"], validate=True))
        run(["xcrun", "simctl", "keychain", identifier, "add-root-cert", str(root)], timeout=25)
        configured = directory / "NewIMIOS.xctestrun"
        configure_run(plans[0], configured, settings)
        result = directory / "NewIMIOS.xcresult"
        argv = ["xcodebuild", "-xctestrun", str(configured), "-destination", "id=" + identifier,
                "-parallel-testing-enabled", "NO", "-resultBundlePath", str(result),
                "-only-testing:NewIMIOSTests/GatewayIntegrationTests", "test-without-building"]
        print("+", " ".join(argv), flush=True)
        completed = subprocess.run(argv, cwd=HERE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180)
        print(redact(completed.stdout, settings).decode(errors="replace"), end="", flush=True)
        if completed.returncode:
            raise RuntimeError("iOS simulator gateway tests failed")
        summary = subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)], timeout=30,
        )
        counts = json.loads(summary)
        if counts.get("passedTests") != 1 or counts.get("failedTests", 0):
            raise RuntimeError("the iOS simulator gateway test did not run")
    print("iOS simulator real TLS gateway and APNs registration passed", flush=True)
