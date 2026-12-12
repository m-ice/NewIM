"""Serve real NewIM gateway traffic from a disposable PostgreSQL container."""

from contextlib import ExitStack, contextmanager
from datetime import datetime
import http.client
import json
import os
from pathlib import Path
import secrets
import selectors
import socket
import socketserver
import ssl
import subprocess
import sys
from tempfile import TemporaryDirectory
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "infra" / "db"))
from gateway_suite import build
from migrate import migration_sql
from runtime import Commands, Database, image_identity

PRIMARY = "harmony_primary"
SECONDARY = "harmony_secondary"
PEER = "harmony_peer"
APPLICATION = "harmony_incoming"
FRIEND_REMARK = "鸿蒙好友备注"
PEER_REMARK = "另一设备的好友备注"
ROOM = "harmony_shared_room"
OTHER_ROOM = "harmony_other_room"
GATEWAY_PORT = 18443
SERVER_PORT = 18080
FIXTURE = "/tmp/newim-harmony-fixture"


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=4)


class ForwardConnection(socketserver.BaseRequestHandler):
    def handle(self):
        relay = self.server
        with relay.lock:
            if not relay.enabled:
                return
            relay.connections.add(self.request)
        try:
            with subprocess.Popen(relay.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, bufsize=0) as process:
                try:
                    self.forward(process)
                finally:
                    stop(process)
        except OSError:
            pass
        finally:
            with relay.lock:
                relay.connections.discard(self.request)

    def forward(self, process):
        self.request.settimeout(10)
        with selectors.DefaultSelector() as ready:
            ready.register(self.request, selectors.EVENT_READ, True)
            ready.register(process.stdout, selectors.EVENT_READ, False)
            while events := ready.select(timeout=110):
                for key, _ in events:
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


class Relay(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, database, port):
        self.command = ["docker", "exec", "-i", database, FIXTURE, "relay", str(port)]
        self.lock = threading.Lock()
        self.enabled = True
        self.connections = set()
        super().__init__(("127.0.0.1", 0), ForwardConnection)

    @property
    def port(self):
        return self.server_address[1]

    def set_enabled(self, enabled):
        with self.lock:
            self.enabled = enabled
            connections = tuple(self.connections) if not enabled else ()
        for connection in connections:
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


@contextmanager
def forward(database, port):
    with Relay(database, port) as relay:
        thread = threading.Thread(target=relay.serve_forever, daemon=True)
        thread.start()
        try:
            yield relay
        finally:
            relay.set_enabled(False)
            relay.shutdown()
            thread.join(timeout=3)


def http_request(relay, method, route, bearer="", body=None, tls=None):
    if tls is None:
        connection = http.client.HTTPConnection("127.0.0.1", relay.port, timeout=4)
    else:
        connection = http.client.HTTPSConnection("127.0.0.1", relay.port, timeout=4, context=tls)
    headers = {"Content-Type": "application/json"}
    if bearer:
        headers["Authorization"] = "Bearer " + bearer
    try:
        connection.request(method, route, json.dumps(body) if body is not None else None, headers)
        response = connection.getresponse()
        data = response.read(65537)
        if len(data) > 65536:
            raise RuntimeError("fixture HTTP response exceeds limit")
        return response.status, data
    finally:
        connection.close()


def json_request(relay, method, route, bearer, body=None, tls=None):
    status, data = http_request(relay, method, route, bearer, body, tls)
    if status != 200:
        raise RuntimeError(f"fixture received HTTP {status} for {route}")
    return json.loads(data)


def wait_ready(relay, route, bearer="", tls=None):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        try:
            status, _ = http_request(relay, "GET", route, bearer, tls=tls)
            if status == 200:
                return
        except (OSError, http.client.HTTPException):
            pass
        time.sleep(0.15)
    raise RuntimeError("fixture service did not become ready")


def launch_service(stack, db, name, settings, *args):
    env = {
        "NEWIM_AUTH_DSN": "host=/var/run/postgresql user=newim_test dbname=newim_test sslmode=disable",
        "NEWIM_AUTH_ALLOW_LOCAL_SOCKET": "1",
        "NEWIM_AUTH_DEVICE_ADMISSION": "1",
        "NEWIM_CONVERSATION_PROJECTION": "1",
        **settings,
    }
    argv = ["docker", "exec"]
    for key, value in env.items():
        argv.extend(["-e", key + "=" + value])
    process = subprocess.Popen([*argv, db.name, "/tmp/" + name, *args],
                               stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    stack.callback(stop, process)


def write_private(db, name, content):
    # The isolated container receives secrets on stdin. Command records only contain a digest.
    argv = ["docker", "exec", "-i", db.name, "sh", "-c", "umask 077; cat > /tmp/" + name]
    db.commands.run(argv, data=content, label="write-" + name)


def admit(server, issuer, user, device_id=None):
    if device_id is None:
        json_request(server, "POST", "/api/v1/internal/users/provision", issuer, {"userId": user})
        device_id = user + "_device"
    result = json_request(server, "POST", "/api/v1/internal/session/admit", issuer,
                          {"userId": user, "deviceId": device_id, "platform": "harmony"})
    if result.get("userId") != user or not result.get("token"):
        raise RuntimeError("fixture admission returned an unexpected account")
    expires = datetime.fromisoformat(result["expiresAt"]).timestamp()
    return {"account": user, "bearer": result["token"], "expiresAtMs": int(expires * 1000)}


class GatewayFixture:
    def __init__(self, database, host, device, pem, credentials, second_device):
        self.database = database
        self.host = host
        self.device = device
        self.pem = pem
        self.credentials = credentials
        self.second_device = second_device
        self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        self.tls.load_verify_locations(cadata=pem)

    def create_room(self, account, room):
        json_request(self.host, "POST", "/api/v1/groups/create", self.credentials[account]["bearer"],
                     {"groupId": room, "profile": {"name": "Device fixture"}, "joinMode": 2,
                      "historyEnabled": True, "memberIds": [PEER]}, self.tls)

    def send(self, room, client_id):
        frame = {"protocolVersion": 1, "kind": "send", "body": {
            "clientMsgId": client_id, "conversationId": room, "version": 1,
            "type": "text", "payload": {"text": "device fixture"},
        }}
        reply = json_request(self.host, "POST", "/api/v1/messages", self.credentials[PEER]["bearer"], frame, self.tls)
        ack = reply.get("body", {})
        if (reply.get("kind") != "send_ack" or ack.get("status") != "SERVER_PERSISTED" or
                ack.get("clientMsgId") != client_id or ack.get("conversationId") != room):
            raise RuntimeError("fixture message did not return the expected durable ACK")

    def check_device_commit(self):
        self.database.wait_sql(
            "SELECT EXISTS(SELECT 1 FROM newim.im_messages WHERE client_msg_id='harmony_sent'"
            " AND sender_id='harmony_primary' AND conversation_id='harmony_shared_room');"
        )

    def settings(self, credential, method="GET", patch=None):
        return json_request(self.host, method, f"/api/v1/conversations/{ROOM}/settings",
                            credential["bearer"], patch, self.tls)

    def check_device_draft(self):
        current = self.settings(self.second_device)
        if (current.get("settingsVersion") != "1" or current.get("draft") != "鸿蒙草稿" or
                current.get("pinned") is not True or current.get("muted") is not True):
            raise RuntimeError("the other device did not read the settings written by the reference HAP")

    def write_other_device_draft(self, expected):
        body = self.settings(self.second_device, "PATCH", {
            "expectedVersion": expected, "draft": "另一设备的草稿",
        })
        if body.get("settingsVersion") != str(int(expected) + 1) or body.get("draft") != "另一设备的草稿":
            raise RuntimeError("the other device did not save its expected draft")

    def friend(self, credential, operation, body):
        return json_request(self.host, "POST", f"/api/v1/friends/{operation}",
                            credential["bearer"], body, self.tls)

    def check_device_friend(self):
        owned = self.friend(self.second_device, "list", {})
        peer = self.friend(self.credentials[PEER], "list", {})
        if ([item.get("remark") for item in owned["page"]["items"]] != [FRIEND_REMARK] or
                [item.get("remark") for item in peer["page"]["items"]] != [""]):
            raise RuntimeError("the two accounts did not see their own friend remark")

    def write_other_device_remark(self):
        answer = self.friend(self.second_device, "remark", {"peerId": PEER, "remark": PEER_REMARK})
        if answer.get("friend", {}).get("remark") != PEER_REMARK:
            raise RuntimeError("the second device did not save its friend remark")


@contextmanager
def gateway_fixture():
    directory = ROOT / "target" / "newim-harmony" / "device-fixture" / uuid.uuid4().hex
    commands = Commands(directory)
    image, platform = image_identity(commands)
    env = dict(os.environ, CGO_ENABLED="0", GOOS="linux", GOARCH=platform.split("/")[1], GOTOOLCHAIN="local")
    binaries = {
        "newim-server": "./server/cmd/newim-server",
        "newim-gateway": "./server/cmd/newim-gateway",
        "newim-harmony-fixture": "./sdk/harmony/native/sessionfixture",
    }
    with ExitStack() as stack:
        with TemporaryDirectory(prefix="bin-", dir=directory) as staging:
            compiled = Path(staging)
            for name, source in binaries.items():
                build(commands, ["go", "build", "-o", str(compiled / name), source], env, "build-" + name)
            db = stack.enter_context(Database(commands, image, platform))
            db.sql(migration_sql())
            for name in binaries:
                commands.run(["docker", "cp", str(compiled / name), db.name + ":/tmp/" + name],
                             label="copy-" + name)
        commands.run(["docker", "exec", db.name, "chmod", "0755", *("/tmp/" + name for name in binaries)],
                     label="make-fixture-executable")
        pem = commands.run(["docker", "exec", db.name, FIXTURE, "certificates", "/tmp"],
                           label="create-fixture-certificate").stdout.decode("ascii")
        issuer = secrets.token_hex(32)
        write_private(db, "harmony-issuer", issuer.encode("ascii"))
        write_private(db, "harmony-sync-keys", json.dumps({
            "activeKeyId": "fixture", "keys": {"fixture": secrets.token_hex(32)},
        }).encode("ascii"))
        launch_service(stack, db, "newim-server", {
            "NEWIM_AUTH_ISSUER_TOKEN_FILE": "/tmp/harmony-issuer", "NEWIM_AUTH_ISSUER_TTL_SECONDS": "600",
            "NEWIM_MESSAGE_HTTP": "1", "NEWIM_PRIVATE_MESSAGE_POLICY": "1", "NEWIM_USER_PROFILE": "1",
            "NEWIM_CONVERSATION_READ_SYNC": "1",
        }, "--api-addr", f"127.0.0.1:{SERVER_PORT}", "--ops-addr", "127.0.0.1:18081")
        with forward(db.name, SERVER_PORT) as server:
            wait_ready(server, "/api/v1/health")
            credentials = {user: admit(server, issuer, user) for user in (PRIMARY, SECONDARY, PEER)}
            second_device = admit(server, issuer, PRIMARY, PRIMARY + "_second")
        launch_service(stack, db, "newim-gateway", {
            "NEWIM_GATEWAY_ADDR": f"127.0.0.1:{GATEWAY_PORT}", "NEWIM_GATEWAY_TLS_CERT_FILE": "/tmp/tls.pem",
            "NEWIM_GATEWAY_TLS_KEY_FILE": "/tmp/tls.key", "NEWIM_CONVERSATION_SYNC": "1",
            "NEWIM_CONVERSATION_SYNC_KEYS_FILE": "/tmp/harmony-sync-keys",
            "NEWIM_CONVERSATION_READ_SYNC": "1", "NEWIM_CONVERSATION_ACCOUNT_SETTINGS": "1",
            "NEWIM_USER_PROFILE": "1", "NEWIM_PRIVATE_MESSAGE_POLICY": "1",
            "NEWIM_TLS_PRIVATE_MESSAGES": "1", "NEWIM_GROUP_HTTP": "1", "NEWIM_FRIEND_HTTP": "1",
        })
        host = stack.enter_context(forward(db.name, GATEWAY_PORT))
        device = stack.enter_context(forward(db.name, GATEWAY_PORT))
        fixture = GatewayFixture(db, host, device, pem, credentials, second_device)
        wait_ready(host, "/api/v1/users/me", credentials[PRIMARY]["bearer"], fixture.tls)
        fixture.create_room(PRIMARY, ROOM)
        fixture.create_room(SECONDARY, OTHER_ROOM)
        fixture.send(OTHER_ROOM, "harmony_isolated")
        applied = fixture.friend(credentials[PEER], "applications", {"requestId": APPLICATION, "peerId": PRIMARY})
        if applied.get("application", {}).get("state") != "pending":
            raise RuntimeError("the incoming friend application was not created")
        yield fixture
    print("Isolated gateway command records:", directory, flush=True)


def check_fixture():
    with gateway_fixture() as fixture:
        credential = fixture.credentials[PRIMARY]["bearer"]
        primary = fixture.credentials[PRIMARY]
        initial = fixture.settings(primary)
        if initial.get("settingsVersion") != "0" or initial.get("draft") != "":
            raise RuntimeError("fixture account settings did not start empty")
        fixture.write_other_device_draft("0")
        current = fixture.settings(primary)
        if current.get("settingsVersion") != "1" or current.get("draft") != "另一设备的草稿":
            raise RuntimeError("primary account did not see the second device's committed draft")
        fixture.send(ROOM, "harmony_fixture_probe")
        json_request(fixture.device, "GET", "/api/v1/users/me", credential, tls=fixture.tls)
        fixture.device.set_enabled(False)
        try:
            http_request(fixture.device, "GET", "/api/v1/users/me", credential, tls=fixture.tls)
        except (OSError, http.client.HTTPException):
            pass
        else:
            raise RuntimeError("isolated device relay still accepted traffic")
        fixture.send(ROOM, "harmony_fixture_offline")
        fixture.device.set_enabled(True)
        json_request(fixture.device, "GET", "/api/v1/users/me", credential, tls=fixture.tls)
    print("Harmony device fixture passed real TLS, persisted messages and settings, and relay isolation", flush=True)


def session_fixture():
    with gateway_fixture() as fixture:
        print(json.dumps({
            "origin": f"https://127.0.0.1:{fixture.host.port}", "pem": fixture.pem,
            "room": ROOM, "otherRoom": OTHER_ROOM,
            "primary": fixture.credentials[PRIMARY], "secondary": fixture.credentials[SECONDARY],
            "peer": fixture.credentials[PEER],
        }), flush=True)
        for line in sys.stdin:
            phase = line.strip()
            if phase == "live":
                fixture.check_device_friend()
                fixture.check_device_draft()
                fixture.check_device_commit()
                fixture.send(ROOM, "harmony_received")
            elif phase == "offline":
                fixture.write_other_device_draft("1")
                fixture.write_other_device_remark()
                fixture.send(ROOM, "harmony_recovered")
            else:
                raise ValueError("unknown gateway test phase")
            print(phase, flush=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["--stdio"]:
        session_fixture()
    elif len(sys.argv) == 1:
        check_fixture()
    else:
        raise SystemExit("usage: device_fixture.py [--stdio]")
