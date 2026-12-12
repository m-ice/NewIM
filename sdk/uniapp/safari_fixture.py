"""Serve the compiled H5 host from an owned Safari TLS fixture."""

from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import re
import selectors
import shlex
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PROBE = HERE / "tests/h5"
PORT = 8443

sys.path.insert(0, str(ROOT / "infra/db"))
from gateway_suite import build
from migrate import migration_sql
from runtime import Commands, Database, image_identity


class LoopbackCommands(Commands):
    def run(self, argv, *, label="command", **options):
        if label == "start-isolated-database":
            if argv[:2] != ["docker", "run"] or "--publish" in argv:
                raise RuntimeError("unexpected Safari fixture container invocation")
            argv = [*argv[:2], "--publish", f"127.0.0.1::{PORT}", *argv[2:]]
        return super().run(argv, label=label, **options)


@contextmanager
def fixture_network(commands):
    owner = uuid4().hex
    name = "newim-safari-test-" + owner
    label = "newim.safari-test"
    try:
        commands.run(["docker", "network", "create", "--label", f"{label}={owner}", name],
                     label="create-owned-network")
        yield name
    finally:
        found = commands.run(["docker", "network", "inspect", "--format", "{{json .Labels}}", name],
                             label="verify-owned-network", check=False)
        if found.returncode == 0:
            if json.loads(found.stdout).get(label) != owner:
                raise RuntimeError("unexpected Safari fixture network owner")
            commands.run(["docker", "network", "rm", name], label="remove-owned-network")


def fixture_origin(commands, db):
    inspected = commands.run(["docker", "inspect", "--type", "container", "--format",
                              "{{json .NetworkSettings.Ports}}", db.name], label="verify-loopback-mapping")
    ports = {name: bindings for name, bindings in json.loads(inspected.stdout).items() if bindings}
    bindings = ports.pop(f"{PORT}/tcp", [])
    if ports or len(bindings) != 1 or bindings[0]["HostIp"] != "127.0.0.1":
        raise RuntimeError("Safari fixture requires exactly one IPv4 loopback port")
    port = int(bindings[0]["HostPort"])
    if not 0 < port <= 65535:
        raise RuntimeError("invalid published Safari fixture port")
    return f"https://127.0.0.1:{port}"


def replace_once(source, before, after):
    if source.count(before) != 1:
        raise RuntimeError("browser SDK fixture layout changed")
    return source.replace(before, after, 1)


def prepare_overlay(staging, route):
    original = ROOT / "tests/integration/gateway/browser_sdk_test.go"
    listener = '\tlistener, err := net.Listen("tcp4", "127.0.0.1:0")'
    readiness = '\tmust(t, json.NewEncoder(os.Stdout).Encode(details))'
    source = replace_once(original.read_text(), '\n\t"sync/atomic"', '\n\t"sync"\n\t"sync/atomic"')
    handlers = (PROBE / "safari-bridge.go.txt").read_text().replace("SAFARI_PATH", route)
    source = replace_once(source, listener, handlers + f'\tlistener, err := net.Listen("tcp4", "0.0.0.0:{PORT}")')
    source = replace_once(source, "; worker-src 'self'; connect-src", "; worker-src 'self'; style-src 'self'; frame-src 'self'; connect-src")
    source = replace_once(source, readiness,
        '\tca, err := os.ReadFile(filepath.Join(filepath.Dir(f.certFile), "tls-root.pem"))\n'
        '\tmust(t, err)\n'
        '\tdelete(details, "sender")\n'
        '\tdelete(details, "receiver")\n'
        '\tdetails["ca"] = string(ca)\n' + readiness)
    browser = staging / original.name
    browser.write_text(source)

    certificates = ROOT / "tests/integration/gateway/fixtures_test.go"
    source = certificates.read_text()
    start = source.index("func makeCertificate(")
    end = source.index("\nfunc (f *fixture) admit(", start)
    replacement = staging / certificates.name
    replacement.write_text(source[:start] + (PROBE / "safari-certificates.go.txt").read_text() + source[end:])
    overlay = staging / "overlay.json"
    overlay.write_text(json.dumps({"Replace": {str(original): str(browser), str(certificates): str(replacement)}}))
    return overlay


def read_ready(process):
    deadline = time.monotonic() + 20
    data = bytearray()
    with selectors.DefaultSelector() as ready:
        ready.register(process.stdout, selectors.EVENT_READ)
        while len(data) < 8192 and ready.select(timeout=max(0, deadline - time.monotonic())):
            chunk = os.read(process.stdout.fileno(), 8192 - len(data))
            if not chunk:
                break
            data.extend(chunk)
            if data.endswith(b"\n"):
                break
    try:
        details = json.loads(data)
        if not all((details["port"] == PORT, details["gatewayRestart"] is True,
                    isinstance(details["ca"], str), isinstance(details["spki"], str))):
            raise ValueError("unexpected record")
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("invalid Safari fixture readiness record") from None
    return {"ca": details["ca"], "spki": details["spki"]}


def check_build_source(commands, binary, candidate, clean):
    buildinfo = commands.run(["go", "version", "-m", str(binary)], label="gateway-buildinfo").stdout.decode()
    settings = buildinfo.splitlines()
    if "\tbuild\tvcs.revision=" + candidate not in settings or (
            clean and "\tbuild\tvcs.modified=false" not in settings):
        raise RuntimeError("Safari gateway binary does not match the checkout")
    (commands.directory / "gateway-buildinfo.txt").write_text(buildinfo)


@contextmanager
def browser_fixture(work, assets, route):
    if not re.fullmatch(r"/fixture/safari-[0-9a-f]{32}", route):
        raise ValueError("invalid Safari fixture route")
    commands = LoopbackCommands(work / "gateway")
    image, platform = image_identity(commands)
    env = dict(os.environ, CGO_ENABLED="0", GOOS="linux", GOARCH=platform.split("/")[1], GOTOOLCHAIN="local")
    flags = shlex.split(env.get("GOFLAGS", ""))
    if any(flag == "-overlay" or flag.startswith("-overlay=") for flag in flags):
        raise RuntimeError("a Go test overlay is already configured")
    candidate = commands.run(["git", "rev-parse", "HEAD"], label="fixture-source").stdout.decode().strip()
    clean = not commands.run(["git", "status", "--porcelain"], label="fixture-source-status").stdout

    with ExitStack() as cleanup:
        with tempfile.TemporaryDirectory(prefix="safari-bin-", dir=work) as temporary:
            staging = Path(temporary)
            overlay = prepare_overlay(staging, route)
            test = staging / "gateway.test"
            gateway = staging / "newim-gateway"
            test_env = dict(env, GOFLAGS=shlex.join([*flags, f"-overlay={overlay}"]))
            build(commands, ["go", "test", "-c", "-tags=integration", "-o", str(test),
                             "./tests/integration/gateway"], test_env, "compile-browser-fixture")
            build(commands, ["go", "build", "-buildvcs=true", "-o", str(gateway), "./server/cmd/newim-gateway"],
                  env, "compile-newim-gateway")
            check_build_source(commands, gateway, candidate, clean)
            network = cleanup.enter_context(fixture_network(commands))
            db = cleanup.enter_context(Database(commands, image, platform, network=network))
            origin = fixture_origin(commands, db)
            db.sql(migration_sql())
            for path in (test, gateway):
                commands.run(["docker", "cp", str(path), f"{db.name}:/tmp/{path.name}"], label=f"copy-{path.name}")
            commands.run(["docker", "cp", str(assets), f"{db.name}:/tmp/web-assets"], label="copy-web-assets")

        argv = ["docker", "exec", "-i", "-e", "NEWIM_GATEWAY_BINARY=/tmp/newim-gateway",
                "-e", "NEWIM_WEB_FIXTURE_ORIGIN=" + origin, "-e", "NEWIM_WEB_FIXTURE_ASSETS=/tmp/web-assets",
                db.name, "/tmp/gateway.test", "-test.run", "^TestBrowserSDKFixture$", "-test.timeout=145s"]
        with (commands.directory / "browser-gateway.log").open("wb") as log:
            with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log) as process:
                try:
                    details = read_ready(process)
                    yield origin, details
                    stdout, _ = process.communicate(b"QUIT\n", timeout=10)
                    if process.returncode or stdout.strip() != b"PASS":
                        raise RuntimeError("Safari browser gateway fixture did not finish")
                finally:
                    if process.poll() is None:
                        process.terminate()
                        try:
                            process.wait(timeout=3)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait(timeout=3)
