"""Run the native reference session suite with the packaged desktop host."""

from contextlib import contextmanager
import os
import sys

from build import ROOT

sys.path[:0] = [str(ROOT / "infra/db"), str(ROOT / "sdk/native/tests")]
from gateway_suite import build
from friend_cases import exercise_friend_cache, exercise_friends
from migrate import migration_sql
from runtime import Commands, Database, image_identity
from tls_host import (
    ACCOUNT, Driver, Pipe, exercise, exercise_authentication_recovery, exercise_logout_during_history,
    exercise_settings, ready,
)


def exercise_friend_sessions(host, tls, work):
    @contextmanager
    def connect_friend(role, account):
        partition = work / f"friend-{role}"
        with Pipe([str(host), "--relay", str(partition), account]) as native:
            driver = Driver(native, tls, role=role, account=account)
            ready(driver.event("network_available"), "friend SDK session reached ready")
            yield driver
            driver.event("logout")
            native.finish()

    exercise_friends(connect_friend)
    exercise_friend_cache(connect_friend)


def run_session(host, work, *, wsl_distro=None):
    fixture = work / "fixture"
    if wsl_distro is None:
        commands = Commands(fixture)
    else:
        from wsl_check import WSLCommands
        commands = WSLCommands(fixture, wsl_distro)
    image, platform = image_identity(commands)
    env = dict(os.environ, CGO_ENABLED="0", GOOS="linux", GOARCH=platform.split("/")[1], GOTOOLCHAIN="local")
    test = "conversationsynchttp.test"
    programs = {
        "NEWIM_GATEWAY_BINARY": "newim-gateway",
        "NEWIM_SERVER_BINARY": "newim-server",
        "NEWIM_SYNC_BACKFILL_BINARY": "newim-sync-backfill",
    }
    build(commands, ["go", "test", "-c", "-tags=integration", "-o", str(fixture / test),
                     "./tests/integration/conversationsynchttp"], env, "compile-session-fixture")
    for name in programs.values():
        build(commands, ["go", "build", "-o", str(fixture / name), "./server/cmd/" + name], env, "compile-" + name)

    root = work / "session-account"
    with Database(commands, image, platform) as db:
        # TestSDKObservabilityBridge checks the exact offline-push schema.
        db.sql(migration_sql(22))
        binaries = [test, *programs.values()]
        for name in binaries:
            commands.run(["docker", "cp", str(fixture / name), db.name + ":/tmp/" + name], label="copy-" + name)
        commands.run(["docker", "exec", db.name, "chmod", "0755", *("/tmp/" + name for name in binaries)],
                     label="make-fixture-executable")
        go = ["docker", "exec", "-i"]
        for key, name in programs.items():
            go.extend(["-e", f"{key}=/tmp/{name}"])
        go.extend([db.name, "/tmp/" + test, "-test.run", "^TestSDKObservabilityBridge$",
                   "-test.count=1", "-test.timeout=120s"])
        if wsl_distro is not None:
            go = commands.docker_argv(go)
        with Pipe(go) as tls:
            exercise_friend_sessions(host, tls, work)
            with Pipe([str(host), "--relay", str(root), ACCOUNT]) as native:
                driver = Driver(native, tls)
                exercise_settings(driver, host, work)
                exercise(driver)
                exercise_authentication_recovery(driver, root)
                exercise_logout_during_history(driver, root)
                native.finish()
            tls.finish(expect_pass=True)
    print("Desktop package passed native SQLite and TLS session recovery")
