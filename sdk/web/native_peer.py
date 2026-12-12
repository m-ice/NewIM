"""Run the linked desktop SDK against the browser gateway's native routes."""

from contextlib import contextmanager
import json
import sys

from build import ROOT

sys.path.insert(0, str(ROOT / "sdk/native/tests"))
from friend_cases import read_cache, sync_page
from tls_host import ACCOUNT, Driver, Pipe, committed_settings, ready, require, settings_result


class FixtureCommands:
    def __init__(self, process):
        self.process = process

    def request(self, line):
        self.process.stdin.write((line + "\n").encode())
        self.process.stdin.flush()
        reply = self.process.stdout.readline(2 * 1024 * 1024 + 4096)
        require(reply.endswith(b"\n") and not reply.startswith(b"--- FAIL"),
                "desktop fixture command failed: " + line.split("\t", 1)[0])
        return reply[:-1].decode()


def send(driver, room, client_id, sequence):
    wire = json.dumps({"protocolVersion": 1, "kind": "send", "body": {
        "conversationId": room, "clientMsgId": client_id, "version": 1,
        "type": "text", "payload": {"text": client_id},
    }}, separators=(",", ":"))
    effects = driver.event("queue_send", body=wire)
    receipts = [item for item in effects if item["type"] == "send_ack"]
    require(len(receipts) == 1 and receipts[0]["conversationSeq"] == sequence,
            "desktop SDK received the durable server acknowledgement")
    return receipts[0]["serverMsgId"]


def check_directory(driver, first_room, second_room, first_pinned):
    first, = driver.event("list_conversations", limit=1, pinnedFirst=True)
    require([item["conversationId"] for item in first["items"]] == [first_room] and first["next"],
            "desktop SDK returned the wrong first conversation page")
    require(bool((first["items"][0]["settings"] or {}).get("pinned")) == first_pinned,
            "desktop view has the wrong pin status")
    second, = driver.event("list_conversations", limit=1, pinnedFirst=True, after=first["next"])
    require([item["conversationId"] for item in second["items"]] == [second_room] and second["next"] is None,
            "desktop SDK returned the wrong second conversation page")


@contextmanager
def desktop_peer(host, work, process, details):
    require(details["receiver"]["account"] == ACCOUNT, "browser and desktop use the same account")
    room = details["nativeRoom"]
    browser_room = details["room"]
    root = work / "desktop-account"
    with Pipe([str(host), "--relay", str(root), ACCOUNT]) as native:
        driver = Driver(native, FixtureCommands(process))
        driver.event("select_conversation", conversationId=room)
        ready(driver.event("network_available"), "desktop SDK bootstrapped with its own device credential")
        original = send(driver, room, "desktop_before_browser", "1")
        effects = driver.event("get_conversation_settings", conversationId=room, requestId="1")
        initial = settings_result(effects, "conversation_settings", "1", room)["settings"]
        require(initial["version"] == "0" and initial["draft"] == "", "desktop read initial settings")
        effects = driver.event("update_conversation_settings", conversationId=room, requestId="2",
                               expectedVersion=initial["version"], pinned=True, draft="桌面草稿")
        saved = settings_result(effects, "conversation_settings", "2", room)["settings"]
        require(saved["version"] == "1" and saved["pinned"] and saved["draft"] == "桌面草稿",
                "desktop pinned the conversation and saved its draft")
        ready(effects, "desktop SDK refreshed after saving")
        check_directory(driver, room, browser_room, True)
        details["nativeMessage"] = original
        driver.event("network_lost")
        yield

        require(native.request("REOPEN") == "READY", "reopen the desktop SQLite account")
        driver.event("select_conversation", conversationId=room)
        ready(driver.event("network_available"), "desktop SDK recovered after browser device revocation")
        settings = committed_settings(driver, room)
        require(settings["version"] == "3" and not settings["pinned"] and settings["draft"] == "浏览器草稿",
                "desktop SQLite recovered the browser unpin and draft")
        check_directory(driver, browser_room, room, False)
        items = driver.event("list_messages", conversationId=room, limit=16)[0]["items"]
        require([(item["clientMsgId"], item["conversationSeq"]) for item in items] == [
            ("desktop_before_browser", "1"), ("browser_for_desktop", "2"),
        ] and items[0]["serverMsgId"] == original, "desktop SQLite recovered both messages in server order")
        require(items[1]["senderId"] == ACCOUNT and
                json.loads(items[1]["payload"])["text"] == "Browser test browser_for_desktop",
                "desktop SQLite recovered the browser message body")
        for _ in range(12):
            progress = sync_page(driver)
            if not progress["hasMore"]:
                break
        else:
            raise AssertionError("desktop friend cache did not finish")
        friends = read_cache(driver)
        sent = read_cache(driver, collection="outgoing")
        require(friends["revision"] == sent["revision"] == progress["revision"] and not friends["items"] and
                [(item["requestId"], item["state"]) for item in sent["items"]] == [("browser-friend", "accepted")],
                "desktop recovered the browser's accepted application and unilateral removal")
        send(driver, room, "desktop_after_browser_revoked", "3")
        driver.event("network_lost")
        native.finish()
        print("PASS desktop gateway persisted message and settings replay, independent device revocation", flush=True)
        print("PASS desktop gateway pinned conversation paging after reopen", flush=True)
        print("PASS desktop gateway friend state after browser revocation", flush=True)
