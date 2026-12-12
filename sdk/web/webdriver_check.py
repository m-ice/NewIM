"""Manage isolated WebDriver sessions for the browser checks."""

from contextlib import contextmanager
from http.client import HTTPConnection
import json
import socket
import subprocess
import sys
import time


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=8)


def driver_request(port, method, path, payload=None, timeout=50):
    connection = HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        body = json.dumps(payload) if payload is not None else None
        connection.request(method, path, body, {"Content-Type": "application/json"})
        response = connection.getresponse()
        value = json.load(response)["value"]
        if response.status != 200:
            error = value.get("error", "unknown error")
            if path == "/session" and value.get("message"):
                error += ": " + value["message"]
            raise RuntimeError(f"WebDriver {method} {response.status}: {error}")
        return value
    finally:
        connection.close()


@contextmanager
def webdriver_session(port, capabilities, timeout):
    opened = driver_request(port, "POST", "/session", {"capabilities": {"alwaysMatch": capabilities}}, timeout)
    path = "/session/" + opened["sessionId"]
    failed = False
    try:
        yield path, opened["capabilities"]
    except BaseException:
        failed = True
        raise
    finally:
        try:
            driver_request(port, "DELETE", path, timeout=10)
        except Exception as error:
            if not failed:
                raise
            print(f"WebDriver session cleanup failed: {error}", file=sys.stderr)


def wait_for_safari_driver(port, driver):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if driver.poll() is not None:
            raise RuntimeError(f"safaridriver exited with status {driver.returncode}")
        try:
            if driver_request(port, "GET", "/status", timeout=1).get("ready"):
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise RuntimeError("safaridriver did not become ready")


@contextmanager
def safari_session(safaridriver, *, tls_fixture=False):
    with socket.socket() as address:
        address.bind(("127.0.0.1", 0))
        port = address.getsockname()[1]
    with subprocess.Popen([str(safaridriver), "--port", str(port)]) as driver:
        try:
            wait_for_safari_driver(port, driver)
            capabilities = {
                "browserName": "safari", "platformName": "macOS", "acceptInsecureCerts": tls_fixture,
                "timeouts": {"script": 35_000},
            }
            with webdriver_session(port, capabilities, timeout=40) as (path, browser):
                print("Safari " + browser["browserVersion"], flush=True)
                yield port, path
        finally:
            stop(driver)
