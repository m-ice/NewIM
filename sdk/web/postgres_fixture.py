"""Provide a disposable PostgreSQL cluster for the hosted Safari gateway test."""

from contextlib import contextmanager, suppress
from pathlib import Path
import os
import signal
import subprocess
import tempfile
import time


@contextmanager
def postgres_socket(binaries, migration, env):
    postgres = binaries / "postgres"
    version = subprocess.check_output([postgres, "--version"], env=env, text=True, timeout=10).strip()
    if version != "postgres (PostgreSQL) 18.6":
        raise RuntimeError("The browser fixture requires PostgreSQL 18.6")
    print(version, flush=True)

    # The default macOS TMPDIR can exceed the Unix socket path length limit.
    with tempfile.TemporaryDirectory(prefix="newim-pg-", dir="/tmp") as directory:
        work = Path(directory).resolve()
        data, socket = work / "data", work / "socket"
        socket.mkdir(mode=0o700)
        subprocess.run([binaries / "initdb", "-D", data, "-U", "newim_test", "--auth-local=trust",
                        "--auth-host=reject", "--no-locale", "--encoding=UTF8", "--no-instructions"],
                       env=env, stdout=subprocess.DEVNULL, check=True, timeout=45)
        connection = ["-h", socket, "-p", "5432", "-U", "newim_test"]
        sql = [binaries / "psql", "-X", "-w", *connection, "-v", "ON_ERROR_STOP=1",
               "-v", "VERBOSITY=sqlstate", "-v", "SHOW_CONTEXT=never"]
        log_path = work / "postgres.log"
        with log_path.open("wb") as log, subprocess.Popen([
            postgres, "-D", data, "-c", "listen_addresses=", "-c", f"unix_socket_directories={socket}",
            "-c", "unix_socket_permissions=0700", "-p", "5432",
        ], env=env, stdout=log, stderr=subprocess.STDOUT) as process:
            try:
                for _ in range(30):
                    if process.poll() is not None:
                        raise RuntimeError("Browser fixture PostgreSQL exited before readiness: " + log_path.read_text()[-2048:])
                    ready = subprocess.run([binaries / "pg_isready", *connection, "-d", "postgres", "-q", "-t", "1"],
                                           env=env, timeout=2)
                    if ready.returncode == 0:
                        break
                    time.sleep(0.2)
                else:
                    raise RuntimeError("Browser fixture PostgreSQL did not become ready")
                subprocess.run([*sql, "-d", "postgres", "-c", "CREATE DATABASE newim_test"],
                               env=env, stdout=subprocess.DEVNULL, check=True, timeout=15)
                subprocess.run([*sql, "-d", "newim_test"], input=migration, text=True,
                               env=env, stdout=subprocess.DEVNULL, check=True, timeout=60)
                yield socket
            finally:
                if process.poll() is None:
                    with suppress(ProcessLookupError):
                        process.send_signal(signal.SIGINT)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=5)
