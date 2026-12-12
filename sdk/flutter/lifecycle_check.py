"""Drive reference app lifecycle events and process replacement on emulators."""
import os
import ssl
import subprocess
import time

from device_check import ANDROID_ID, IOS_ID, fixture_defines, flutter_test, run, send_peer

PREFIX = "NEWIM_LIFECYCLE_"


def expect_marker(lines, expected):
    wanted = PREFIX + expected
    for line in lines:
        if line == wanted:
            return ""
        if line.startswith(wanted + " "):
            return line.removeprefix(wanted + " ")
        if line.startswith(PREFIX):
            raise RuntimeError(f"Expected lifecycle marker {expected}, saw {line.split()[0]}")
    raise RuntimeError(f"Missing lifecycle marker {expected}")


def background(platform, device, *, lock=False):
    if platform == "android":
        action = "KEYCODE_SLEEP" if lock else "KEYCODE_HOME"
        run([*device, "shell", "input", "keyevent", action])
    else:
        run(["xcrun", "simctl", "launch", device, "com.apple.Preferences"])


def foreground(platform, device, *, unlock=False):
    if platform == "android":
        if unlock:
            run([*device, "shell", "input", "keyevent", "KEYCODE_WAKEUP"])
            run([*device, "shell", "wm", "dismiss-keyguard"])
        run([*device, "shell", "am", "start", "-W", "-n", f"{ANDROID_ID}/.MainActivity"])
    else:
        run(["xcrun", "simctl", "launch", device, IOS_ID])


def stop_app(platform, device, pid):
    if platform == "android":
        argv = [*device, "shell", "pidof", ANDROID_ID]
        before = run(argv, stdout=subprocess.PIPE, text=True).stdout.split()
        if str(pid) not in before:
            raise RuntimeError("The queued checkpoint was outside the Android app process")
        run([*device, "shell", "am", "force-stop", ANDROID_ID])
        after = subprocess.run(argv, stdout=subprocess.PIPE, text=True, timeout=15)
        if after.stdout.strip() or after.returncode != 1:
            raise RuntimeError("The Android app did not exit")
    else:
        os.kill(pid, 0)
        run(["xcrun", "simctl", "terminate", device, IOS_ID])
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.1)
        raise RuntimeError("The iOS simulator app did not exit")


def run_lifecycle(identifier, device, platform, settings, origin, peer_port, transport, root, environment,
                  provision=None):
    tls = ssl.create_default_context(cadata=ssl.DER_cert_to_PEM_cert(root))
    names = ("BACKGROUND", "OFFLINE", "OUTBOX")
    if platform == "android":
        names += ("LOW_MEMORY",)
    defines = fixture_defines(platform, settings, origin, *names)
    with flutter_test(identifier, "lifecycle", dict(defines, PHASE="before"), settings,
                      environment, provision) as (_, lines):
        before_pid = int(expect_marker(lines, "PID"))
        if platform == "android":
            expect_marker(lines, "MEMORY_PRESSURE")
            run([*device, "shell", "am", "send-trim-memory", ANDROID_ID, "RUNNING_CRITICAL"])
            expect_marker(lines, "MEMORY_PRESSURE_DELIVERED")
            send_peer(peer_port, tls, settings, defines["LOW_MEMORY"])
            expect_marker(lines, "MEMORY_PRESSURE_RECOVERED")
            print("Android memory-pressure callback preserved the committed session and live delivery", flush=True)
        expect_marker(lines, "BACKGROUND")
        background(platform, device)
        expect_marker(lines, "BACKGROUND_PAUSED")
        with transport.disconnect(require_active=False):
            send_peer(peer_port, tls, settings, defines["BACKGROUND"])
        foreground(platform, device)

        expect_marker(lines, "OFFLINE")
        with transport.disconnect(require_active=False):
            background(platform, device, lock=True)
            expect_marker(lines, "OFFLINE_PAUSED")
            foreground(platform, device, unlock=True)
            expect_marker(lines, "QUEUED")
            stop_app(platform, device, before_pid)
            send_peer(peer_port, tls, settings, defines["OFFLINE"])

    with flutter_test(identifier, "lifecycle", dict(defines, PHASE="after"), settings,
                      environment, provision) as (child, lines):
        after_pid = int(expect_marker(lines, "PID"))
        if before_pid == after_pid:
            raise RuntimeError(f"{platform} reused the original app process")
        expect_marker(lines, "RESTORED")
        passed = False
        for line in lines:
            if "+1: All tests passed!" in line:
                passed = True
        if child.wait(timeout=10) or not passed:
            raise RuntimeError(f"{platform} Flutter lifecycle scenario failed")
    print(f"{platform} Flutter outbox and missed delivery recovered across a new app process", flush=True)
