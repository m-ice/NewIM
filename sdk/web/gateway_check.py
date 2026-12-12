"""Drive the packaged Web Worker against an isolated production TLS gateway."""

from contextlib import contextmanager, nullcontext, suppress
import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading

from build import HERE, ROOT, package
from check import debug_port
from webdriver_check import driver_request, safari_session, stop, webdriver_session

sys.path.insert(0, str(ROOT / "infra/db"))
from gateway_suite import build
from migrate import migration_sql
from runtime import Commands, Database, image_identity


class ForwardConnection(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            with subprocess.Popen(self.server.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, bufsize=0) as process:
                self.forward(process)
        except OSError:
            pass

    def forward(self, process):
        self.request.settimeout(10)
        # A full pipe in one direction must not stop the other from draining.
        upstream = threading.Thread(target=self.forward_input, args=(process.stdin,), daemon=True)
        try:
            upstream.start()
            with selectors.DefaultSelector() as ready:
                ready.register(process.stdout, selectors.EVENT_READ)
                while ready.select(timeout=90):
                    data = process.stdout.read(65536)
                    if not data:
                        return
                    self.request.sendall(data)
        finally:
            with suppress(OSError):
                self.request.shutdown(socket.SHUT_RD)
            stop(process)
            if upstream.ident is not None:
                upstream.join(timeout=2)

    def forward_input(self, pipe):
        with pipe, suppress(OSError), selectors.DefaultSelector() as ready:
            ready.register(self.request, selectors.EVENT_READ)
            while ready.select(timeout=90):
                data = self.request.recv(65536)
                if not data:
                    return
                remaining = memoryview(data)
                while remaining:
                    remaining = remaining[pipe.write(remaining):]


class Relay(socketserver.ThreadingTCPServer):
    daemon_threads = True


def build_fixture(commands, env):
    directory = commands.directory
    build(commands, ["go", "test", "-c", "-tags=integration", "-o", str(directory / "gateway.test"),
                     "./tests/integration/gateway"], env, "compile-browser-fixture")
    for name, package in (("newim-gateway", "./server/cmd/newim-gateway"), ("web-relay", "./sdk/web/tests/relay")):
        build(commands, ["go", "build", "-o", str(directory / name), package], env, "compile-" + name)


def fixture_environment(binary, assets, origin, desktop_host):
    settings = {"NEWIM_GATEWAY_BINARY": str(binary), "NEWIM_WEB_FIXTURE_ORIGIN": origin,
                "NEWIM_WEB_FIXTURE_ASSETS": str(assets)}
    if desktop_host is not None:
        from native_peer import ACCOUNT
        settings["NEWIM_WEB_FIXTURE_NATIVE_ACCOUNT"] = ACCOUNT
    return settings


@contextmanager
def serve_fixture(argv, relay, relay_prefix, work, desktop_host, *, env=None):
    with subprocess.Popen([*argv, "-test.run", "^TestBrowserSDKFixture$", "-test.timeout=85s"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env,
                          start_new_session=env is not None) as process:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(process.stdout, selectors.EVENT_READ)
                if not ready.select(timeout=15):
                    raise RuntimeError("browser gateway fixture readiness timed out")
            try:
                details = json.loads(process.stdout.readline(4096))
            except (UnicodeError, ValueError):
                # Startup errors occur before the credential record is written.
                startup = process.stdout.read(4096).decode(errors="replace")
                raise RuntimeError("browser gateway fixture failed to start\n" + startup) from None
            relay.command = [*relay_prefix, str(details.pop("port"))]
            thread = threading.Thread(target=relay.serve_forever, daemon=True)
            thread.start()
            try:
                if desktop_host is not None:
                    from native_peer import desktop_peer
                    peer = desktop_peer(desktop_host, work, process, details)
                else:
                    peer = nullcontext()
                with peer:
                    yield details
            finally:
                relay.shutdown()
                thread.join(timeout=3)
            process.stdin.write(b"QUIT\n")
            process.stdin.flush()
            stdout, _ = process.communicate(timeout=10)
            if process.returncode or stdout.strip() != b"PASS":
                raise RuntimeError("browser gateway fixture did not finish")
        finally:
            if env is not None:
                # Native Go gateway children belong to this fixture's process group.
                with suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGTERM)
            try:
                stop(process)
            finally:
                if env is not None:
                    with suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)


@contextmanager
def fixture(commands, assets, desktop_host):
    image, platform = image_identity(commands)
    env = dict(os.environ, CGO_ENABLED="0", GOOS="linux", GOARCH=platform.split("/")[1], GOTOOLCHAIN="local")
    directory = commands.directory
    build_fixture(commands, env)
    with Database(commands, image, platform) as db, Relay(("127.0.0.1", 0), ForwardConnection) as relay:
        db.sql(migration_sql())
        for name in ("gateway.test", "newim-gateway", "web-relay"):
            commands.run(["docker", "cp", str(directory / name), db.name + ":/tmp/" + name], label="copy-" + name)
        commands.run(["docker", "cp", str(assets), db.name + ":/tmp/web-assets"], label="copy-web-assets")
        origin = f"https://127.0.0.1:{relay.server_address[1]}"
        settings = fixture_environment("/tmp/newim-gateway", "/tmp/web-assets", origin, desktop_host)
        argv = ["docker", "exec", "-i"]
        for key, value in settings.items():
            argv.extend(["-e", f"{key}={value}"])
        argv.extend([db.name, "/tmp/gateway.test"])
        with serve_fixture(argv, relay, ["docker", "exec", "-i", db.name, "/tmp/web-relay"],
                           directory.parent, desktop_host) as details:
            yield origin, details


@contextmanager
def native_fixture(commands, assets, desktop_host, postgres_bin):
    from postgres_fixture import postgres_socket

    env = {key: val for key, val in os.environ.items()
           if not key.startswith(("NEWIM_", "PG")) and key not in {"GOOS", "GOARCH"}}
    env.update(CGO_ENABLED="0", GOTOOLCHAIN="local")
    build_fixture(commands, env)
    directory = commands.directory
    with postgres_socket(postgres_bin, migration_sql(), env) as socket, Relay(("127.0.0.1", 0), ForwardConnection) as relay:
        origin = f"https://127.0.0.1:{relay.server_address[1]}"
        settings = fixture_environment(directory / "newim-gateway", assets, origin, desktop_host)
        settings["NEWIM_WEB_FIXTURE_PG_SOCKET"] = str(socket)
        with serve_fixture([directory / "gateway.test"], relay, [directory / "web-relay"],
                           directory.parent, desktop_host, env=dict(env, **settings)) as details:
            yield origin, details


@contextmanager
def packaged_gateway(assets=None, *, desktop_host=None, postgres_bin=None):
    with tempfile.TemporaryDirectory(prefix="newim-browser-gateway-") as temporary:
        work = Path(temporary).resolve()
        if assets is None:
            assets = work / "assets"
            packaged = package(work / "package")
            shutil.copytree(packaged / "sdk/web/src", assets)
            shutil.copyfile(HERE / "tests/gateway-page.mjs", assets / "gateway-page.mjs")
        commands = Commands(work / "commands")
        backend = (native_fixture(commands, assets, desktop_host, postgres_bin) if postgres_bin is not None
                   else fixture(commands, assets, desktop_host))
        with backend as (origin, details):
            yield work, origin, details


def browser_gateway(chrome, *, assets=None, runner=HERE / "tests/gateway-runner.mjs", desktop_host=None):
    version = subprocess.check_output([str(chrome), "--version"], text=True, timeout=10)
    print(version.strip(), flush=True)
    with packaged_gateway(assets, desktop_host=desktop_host) as (work, origin, details), (work / "browser.log").open("wb") as log:
        # Trust only the ephemeral loopback fixture's public key in this browser profile.
        pin = details.pop("spki")
        profile = work / "chromium"
        browser = subprocess.Popen([str(chrome), "--headless", "--no-first-run", "--disable-background-networking",
                                    "--remote-debugging-port=0", f"--user-data-dir={profile}",
                                    "--ignore-certificate-errors-spki-list=" + pin, "about:blank"],
                                   stdout=log, stderr=subprocess.STDOUT)
        try:
            port = debug_port(profile, browser)
            subprocess.run(["node", str(runner), port, origin],
                           input=json.dumps(details).encode(), check=True, timeout=65)
        finally:
            stop(browser)


def firefox_bidi_gateway(firefox, *, assets, runner):
    version = subprocess.check_output([str(firefox), "--version"], text=True, timeout=10)
    print(version.strip(), flush=True)
    with packaged_gateway(assets) as (work, origin, details), (work / "firefox.log").open("wb") as log:
        details.pop("spki")
        profile = work / "profile"
        profile.mkdir()
        env = dict(os.environ, MOZ_APP_DATA=str(work / "firefox-data"), MOZ_LOCAL_APP_DATA=str(work / "firefox-cache"))
        browser = subprocess.Popen([str(firefox), "--headless", "--no-remote", "--profile", str(profile),
                                    "--remote-debugging-port", "0", "about:blank"], env=env,
                                   stdout=log, stderr=subprocess.STDOUT)
        try:
            port = debug_port(profile, browser, "firefox")
            subprocess.run(["node", str(runner), port, origin, "firefox"],
                           input=json.dumps(details).encode(), check=True, timeout=65)
        finally:
            stop(browser)


def webdriver_gateway(port, path, origin, details, browser):
    checks = ["open timeout", "account proof", "live delivery", "same session recovery", "persisted replay", "revocation",
              "friend cache restart", "conversation settings"]
    if details.get("gatewayRestart"):
        checks.append("gateway process replacement")
    if "nativeRoom" in details:
        checks.extend(("desktop device replay", "pinned conversation paging"))
    driver_request(port, "POST", path + "/url", {"url": origin})
    outcome = driver_request(port, "POST", path + "/execute/async", {"args": [details], "script": """
const [fixture, done] = arguments;
import('/gateway-page.mjs').then(module => module.run(fixture))
  .then(checks => done({checks}), error => done({error: error.message}));
"""})
    if outcome.get("checks") != checks:
        raise RuntimeError(browser + " gateway check: " + outcome.get("error", "unexpected results"))
    for label in checks:
        print("PASS browser gateway " + label)


def firefox_gateway(firefox, geckodriver, *, desktop_host=None):
    with packaged_gateway(desktop_host=desktop_host) as (work, origin, details), (work / "firefox.log").open("wb") as log:
        details.pop("spki")
        # Keep application data separate from the user's Firefox install, including on macOS 27.
        env = dict(os.environ, MOZ_APP_DATA=str(work / "firefox-data"), MOZ_LOCAL_APP_DATA=str(work / "firefox-cache"))
        driver = subprocess.Popen([str(geckodriver), "--host", "127.0.0.1", "--port", "0",
                                   "--profile-root", str(work)], env=env, stdout=subprocess.PIPE, stderr=log)
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(driver.stdout, selectors.EVENT_READ)
                if not ready.select(timeout=10):
                    raise RuntimeError("geckodriver did not start")
            line = driver.stdout.readline().decode().strip()
            prefix, _, port = line.rpartition("Listening on 127.0.0.1:")
            if not prefix or not port.isdecimal():
                raise RuntimeError("geckodriver did not publish its loopback port")
            port = int(port)
            # The isolated Firefox profile navigates only to the loopback TLS fixture.
            capabilities = {
                "browserName": "firefox", "acceptInsecureCerts": True, "timeouts": {"script": 35_000},
                "moz:firefoxOptions": {"binary": str(firefox), "args": ["-headless"]},
            }
            with webdriver_session(port, capabilities, timeout=20) as (path, browser):
                print("Mozilla Firefox " + browser["browserVersion"], flush=True)
                webdriver_gateway(port, path, origin, details, "Firefox")
        finally:
            stop(driver)


def safari_gateway(safaridriver, *, desktop_host=None, postgres_bin=None):
    with safari_session(safaridriver, tls_fixture=True) as (port, path), \
            packaged_gateway(desktop_host=desktop_host, postgres_bin=postgres_bin) as (_, origin, details):
        details.pop("spki")
        webdriver_gateway(port, path, origin, details, "Safari")
