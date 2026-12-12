#!/usr/bin/env python3
"""Run Web SDK storage and gateway acceptance in isolated browser profiles."""

import argparse
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time

from build import ROOT, build_wasm
from webdriver_check import safari_session, stop

HERE = Path(__file__).resolve().parent
CHROME_MAC = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")


def find_chrome():
    if CHROME_MAC.is_file():
        return CHROME_MAC
    for name in ("google-chrome", "chromium", "chromium-browser"):
        path = shutil.which(name)
        if path:
            return Path(path)
    raise RuntimeError("Set --chrome to a Chromium executable")


def serve_files(wasm):
    routes = {
        "/": ("text/html", b"<!doctype html><meta charset=utf-8><title>NewIM storage test</title>"),
        "/webdriver": ("text/html", b"<!doctype html><meta charset=utf-8><title>NewIM storage test</title>"
                       b'<script type="module" src="/tests/storage-webdriver-page.mjs"></script>'),
        "/src/indexed-store.mjs": ("text/javascript", (HERE / "src/indexed-store.mjs").read_bytes()),
        "/src/session-transaction.mjs": ("text/javascript", (HERE / "src/session-transaction.mjs").read_bytes()),
        "/src/sqlite-blocks.mjs": ("text/javascript", (HERE / "src/sqlite-blocks.mjs").read_bytes()),
        "/src/wasm-session.mjs": ("text/javascript", (HERE / "src/wasm-session.mjs").read_bytes()),
        "/newim_web.wasm": ("application/wasm", wasm),
        "/fixtures/send-ack.json": ("application/json", (ROOT / "tests/compatibility/send-ack/fixtures/frames.json").read_bytes()),
        "/tests/storage-page.mjs": ("text/javascript", (HERE / "tests/storage-page.mjs").read_bytes()),
        "/tests/storage-webdriver-page.mjs": ("text/javascript", (HERE / "tests/storage-webdriver-page.mjs").read_bytes()),
        "/tests/session-worker.mjs": ("text/javascript", (HERE / "tests/session-worker.mjs").read_bytes()),
    }

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            kind, data = routes.get(self.path, ("text/plain", b""))
            self.send_response(200 if self.path in routes else 404)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'")
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    return ThreadingHTTPServer(("127.0.0.1", 0), Handler)


def debug_port(profile, process, browser="chromium"):
    filename = "WebDriverBiDiServer.json" if browser == "firefox" else "DevToolsActivePort"
    port_file = profile / filename
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"{browser} exited during startup with status {process.returncode}")
        if port_file.is_file():
            contents = port_file.read_text()
            if browser == "firefox":
                try:
                    address = json.loads(contents)
                except ValueError:
                    time.sleep(0.1)
                    continue
                if address.get("ws_host") == "127.0.0.1" and 0 < address.get("ws_port", 0) < 65536:
                    return str(address["ws_port"])
            else:
                values = contents.splitlines()
                if values and values[0].isdigit():
                    return values[0]
        time.sleep(0.1)
    raise RuntimeError(f"{browser} did not publish its test debugging port")


@contextmanager
def storage_server():
    wasm = build_wasm().read_bytes()
    print(f"WASM {hashlib.sha256(wasm).hexdigest()} ({len(wasm)} bytes)", flush=True)
    with serve_files(wasm) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            thread.join(timeout=3)


def webdriver_storage(port, path):
    with storage_server() as origin:
        subprocess.run(["node", str(HERE / "tests/storage-runner.mjs"), "webdriver", str(port), origin, "tabs", path],
                       check=True, timeout=120)


def storage(executable, browser="chromium"):
    version = subprocess.check_output([str(executable), "--version"], text=True, timeout=10)
    print(version.strip(), flush=True)
    with tempfile.TemporaryDirectory(prefix="newim-web-storage-") as directory, storage_server() as origin:
        work = Path(directory).resolve()
        profile = work / "profile"
        profile.mkdir()
        if browser == "firefox":
            argv = [str(executable), "--headless", "--no-remote", "--profile", str(profile),
                    "--remote-debugging-port", "0", "about:blank"]
            env = dict(os.environ, MOZ_APP_DATA=str(work / "firefox-data"), MOZ_LOCAL_APP_DATA=str(work / "firefox-cache"))
            listener = profile / "WebDriverBiDiServer.json"
        else:
            argv = [str(executable), "--headless", "--no-first-run", "--disable-background-networking",
                    "--remote-debugging-port=0", f"--user-data-dir={profile}", "about:blank"]
            env = None
            listener = profile / "DevToolsActivePort"
        for phase in ("initial", "restart"):
            listener.unlink(missing_ok=True)
            if browser == "firefox" and phase == "restart":
                (profile / "user.js").write_text('user_pref("dom.quotaManager.temporaryStorage.fixedLimit", 512);\n')
            with (work / f"browser-{phase}.log").open("wb") as log:
                process = subprocess.Popen(argv, env=env, stdout=log, stderr=subprocess.STDOUT)
                try:
                    port = debug_port(profile, process, browser)
                    subprocess.run(["node", str(HERE / "tests/storage-runner.mjs"), browser, port, origin, phase],
                                   check=True, timeout=60)
                finally:
                    stop(process)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=("storage", "gateway"))
    browsers = parser.add_mutually_exclusive_group()
    browsers.add_argument("--chrome", type=Path)
    browsers.add_argument("--firefox", type=Path)
    browsers.add_argument("--safari", action="store_true", help="run the check with macOS Safari WebDriver")
    parser.add_argument("--geckodriver", type=Path)
    parser.add_argument("--desktop-host", type=Path, help="use the packaged desktop reference host in the gateway fixture")
    parser.add_argument("--postgres-bin", type=Path, help="use an isolated native PostgreSQL 18.6 cluster for Safari gateway")
    args = parser.parse_args()
    if args.postgres_bin is not None and (not args.safari or args.suite != "gateway"):
        parser.error("--postgres-bin requires gateway --safari")
    if args.geckodriver and (not args.firefox or args.suite != "gateway"):
        parser.error("--geckodriver requires gateway --firefox")
    if args.desktop_host and args.suite != "gateway":
        parser.error("--desktop-host requires gateway")
    if args.safari:
        driver = shutil.which("safaridriver")
        if not driver:
            parser.error("--safari requires macOS safaridriver")
        safaridriver = Path(driver)
    if args.suite == "storage":
        if args.safari:
            with safari_session(safaridriver) as (port, path):
                webdriver_storage(port, path)
        elif args.firefox:
            storage(args.firefox.resolve(strict=True), "firefox")
        else:
            storage((args.chrome or find_chrome()).resolve(strict=True))
    else:
        from gateway_check import browser_gateway, firefox_gateway, safari_gateway
        desktop_host = args.desktop_host.resolve(strict=True) if args.desktop_host else None
        if args.safari:
            postgres_bin = args.postgres_bin.resolve(strict=True) if args.postgres_bin is not None else None
            safari_gateway(safaridriver, desktop_host=desktop_host, postgres_bin=postgres_bin)
        elif args.firefox:
            driver = args.geckodriver or shutil.which("geckodriver")
            if not driver:
                parser.error("set --geckodriver to a GeckoDriver executable")
            firefox_gateway(args.firefox.resolve(strict=True), Path(driver).resolve(strict=True), desktop_host=desktop_host)
        else:
            browser_gateway((args.chrome or find_chrome()).resolve(strict=True), desktop_host=desktop_host)
        if args.postgres_bin is None:
            subprocess.run(["make", "gateway-check", "gateway-security", "gateway-recovery"],
                           cwd=ROOT, check=True, timeout=240)


if __name__ == "__main__":
    main()
