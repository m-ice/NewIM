"""Friend operations exercised through the C ABI and the owned TLS gateway."""

import json

ALICE = "sdk_bridge_alice"
BOB = "sdk_bridge_bob"
OBSERVER = "sdk_bridge_observer"


def require(ok, label):
    if not ok:
        raise AssertionError(label)


def command(sequence, operation, **body):
    return {"type": "friend_request", "requestId": str(sequence),
            "request": {"operation": operation, **body}}


def result(effects, request, *, code=None):
    expected = "friend_failed" if code else "friend_result"
    events = [event for event in effects if event["type"] in {"friend_result", "friend_failed"}]
    require(len(events) == 1 and events[0]["type"] == expected, "one correlated friend result")
    event = events[0]
    require(event["requestId"] == request["requestId"] and
            event["operation"] == request["request"]["operation"], "friend operation identity")
    if code:
        require(event["code"] == code, "stable friend failure")
        return None
    return event["result"]


def call(driver, sequence, operation, *, code=None, **body):
    request = command(sequence, operation, **body)
    return result(driver.run(driver.step(request)), request, code=code)


def read_changes(driver, start):
    items = []
    cursor = start
    for offset in range(10):
        page = call(driver, 100 + offset, "changes", afterRevision=cursor, limit=1)["page"]
        for entry in page["items"]:
            require(entry["revision"] == str(int(cursor) + 1), "contiguous committed friend revision")
            cursor = entry["revision"]
            items.append(entry)
        if not page["hasMore"]:
            require(cursor == page["latestRevision"], "finished at the friend stream head")
            return items, cursor
    raise AssertionError("friend changes did not complete within the fixture bound")


def exercise_friends(connect):
    apply = command(1, "apply", requestId="first-application", peerId=BOB, message="好友申请")
    with connect("phone", ALICE) as driver:
        effects = driver.step(apply)
        require(len(effects) == 1 and effects[0]["path"] == "/api/v1/friends/applications",
                "application uses the fixed TLS route")
        effect = effects[0]
        status, body = driver.http("phone", effect["path"], effect["body"])
        require(status == 200, "fixture committed the friend application")
        failure = {"type": "transport_failed", "operation": effect["operation"], "reason": "temporary"}
        result(driver.step(failure), apply, code="FRIEND_WRITE_UNCONFIRMED")
        late = {"type": "http", "operation": effect["operation"], "status": status,
                "verified": True, "body": body}
        require(not driver.step(late, status=1), "late write reply ignored")
        replay = result(driver.run(driver.step(apply)), apply)["application"]
        require(replay["state"] == "pending" and replay["requestId"] == "first-application",
                "retry keeps the original application ID")
        retry_effect, = driver.step(apply)
        unknown = {"type": "http", "operation": retry_effect["operation"], "status": 408,
                   "verified": True, "body": '{"version":1,"error":{"code":"REQUEST_TIMEOUT"}}'}
        result(driver.step(unknown), apply, code="FRIEND_WRITE_UNCONFIRMED")
        call(driver, 2, "apply", requestId="competing-application", peerId=BOB,
             code="FRIEND_APPLICATION_PENDING")

    with connect("observer", OBSERVER) as driver:
        call(driver, 1, "respond", applicantId=ALICE, requestId="first-application",
             decision="accept", code="FRIEND_NOT_FOUND")
        changes, cursor = read_changes(driver, "0")
        require(not changes and cursor == "0", "unrelated account cannot read another account's changes")

    with connect("peer", BOB) as driver:
        page = call(driver, 1, "list_applications", direction="incoming", limit=1)["page"]
        require([item["requestId"] for item in page["items"]] == ["first-application"],
                "recipient sees the committed application")
        continued = call(driver, 2, "list_applications", direction="incoming",
                         afterApplicantId=ALICE, afterRequestId="first-application", limit=1)["page"]
        require(not continued["items"], "continued application list uses both cursor fields")
        approved = call(driver, 3, "respond", applicantId=ALICE, requestId="first-application",
                        decision="accept")["application"]
        require(approved["state"] == "accepted", "recipient approved the application")

    with connect("next", ALICE) as driver:
        friends = call(driver, 1, "list", limit=1)["page"]
        require([edge["profile"]["userId"] for edge in friends["items"]] == [BOB],
                "same-account second SDK device sees the committed relationship")
        continued = call(driver, 2, "list", afterPeerId=BOB, limit=1)["page"]
        require(not continued["items"], "friend list resumes after its tail")
        edge = call(driver, 3, "remark", peerId=BOB, remark="同账号的备注")["friend"]
        require(edge["remark"] == "同账号的备注", "remark uses the current account")
        changes, cursor = read_changes(driver, "0")
        require([item["kind"] for item in changes] ==
                ["application_changed", "application_changed", "friend_upserted", "friend_upserted"],
                "replayed application, acceptance, relationship and remark in order")

    with connect("phone", ALICE) as driver:
        empty, resumed = read_changes(driver, cursor)
        require(not empty and resumed == cursor, "second SDK device can resume at the applied revision")
        require(call(driver, 1, "remove", peerId=BOB)["removed"], "relationship removal committed")
        changes, _ = read_changes(driver, cursor)
        require([item["kind"] for item in changes] == ["friend_removed"], "resume reads only the new removal")
        pending = command(2, "list")
        effect, = driver.step(pending)
        response, raw = driver.http("phone", effect["path"], effect["body"])
        effects = driver.step({"type": "network_lost"})
        result(effects, pending, code="FRIEND_UNAVAILABLE")
        require(any(item["type"] == "cancel" and item["operation"] == effect["operation"] for item in effects),
                "disconnect cancels the old friend operation")
        driver.run(effects)
        require(not driver.step({"type": "http", "operation": effect["operation"],
                                 "status": response, "verified": True, "body": raw}, status=1),
                "late read reply did not publish friend data")

    with connect("peer", BOB) as driver:
        page = call(driver, 1, "list")["page"]
        require(len(page["items"]) == 1 and page["items"][0]["profile"]["userId"] == ALICE and
                page["items"][0]["remark"] == "", "peer retains its own relationship without the owner's remark")
        for sequence, remote, expected in (
            (2, "PROXY_AUTH_UNKNOWN", "FRIEND_WRITE_UNCONFIRMED"),
            (3, "AUTH_INVALID_TOKEN", "AUTH_INVALID_TOKEN"),
        ):
            request = command(sequence, "remark", peerId=ALICE, remark="重鉴权")
            effect, = driver.step(request)
            reply = {"type": "http", "operation": effect["operation"], "status": 401,
                     "verified": True, "body": json.dumps({"version": 1, "error": {"code": remote}})}
            effects = driver.step(reply)
            result(effects, request, code=expected)
            require(any(item["type"] == "credentials_required" and item["cause"] == "rejected"
                        for item in effects), "a verified 401 still triggers authentication recovery")
            observed = driver.run(effects)
            require(any(item["type"] == "ready" for item in observed), "friend session re-authenticated")

    print("native friend operations passed across accounts and TLS devices", flush=True)


def read_cache(driver, collection="friends", limit=10, **after):
    page, = driver.event("list_cached_friends", requestId="cache", collection=collection,
                         limit=limit, **after)
    require(page["type"] == "cached_friends" and page["requestId"] == "cache" and
            page["collection"] == collection, "cached friend response identity")
    return page


def sync_page(driver, **options):
    progress, = driver.event("sync_friends", requestId="cached-sync", **options)
    require(progress["type"] == "friends_synced" and progress["requestId"] == "cached-sync",
            "cached friend progress identity")
    return progress


def accept_as(driver, role, request_id):
    status, _ = driver.http(
        role, "/api/v1/friends/applications/respond",
        json.dumps({"applicantId": ALICE, "requestId": request_id, "decision": "accept"}),
    )
    require(status == 200, "second account approved through TLS")


def exercise_friend_cache(connect):
    with connect("phone", ALICE) as driver:
        call(driver, 1, "apply", requestId="cache-bob", peerId=BOB)
        accept_as(driver, "peer", "cache-bob")
        call(driver, 11, "remark", peerId=BOB, remark="删除前的备注")
        call(driver, 2, "apply", requestId="cache-observer", peerId=OBSERVER)
        accept_as(driver, "observer", "cache-observer")
        anchor = sync_page(driver)
        require(anchor["hasMore"] and anchor["revision"] is None, "anchor is not publishable")
        staged = sync_page(driver, limit=1)
        require(staged["hasMore"] and staged["revision"] is None, "first stage keeps the view hidden")

        require(call(driver, 3, "remove", peerId=BOB)["removed"], "remove the first staged friend")
        call(driver, 4, "remark", peerId=OBSERVER, remark="取页后更新")
        call(driver, 5, "apply", requestId="cache-rejoin", peerId=BOB)
        accept_as(driver, "peer", "cache-rejoin")
        require(read_cache(driver)["items"] == [], "changes and lists remain unpublished during bootstrap")
        for _ in range(12):
            progress = sync_page(driver)
            if not progress["hasMore"]:
                break
        else:
            raise AssertionError("friend cache bootstrap did not reach the head")
        published = read_cache(driver)
        require(progress["revision"] == published["revision"], "publication includes its revision")
        require([(row["profile"]["userId"], row["remark"]) for row in published["items"]] ==
                [(BOB, ""), (OBSERVER, "取页后更新")], "published view reconciles removal, re-add and remark")
        first = read_cache(driver, limit=1)
        require(first["next"] == {"id": BOB}, "friend cache provides a stable continuation key")
        tail = read_cache(driver, afterId=first["next"]["id"])
        require(tail["items"][0]["profile"]["userId"] == OBSERVER and tail["next"] is None,
                "friend cache list uses the tail ID to continue")
        applications = read_cache(driver, collection="outgoing", limit=1)
        tail = applications["next"]
        require(len(applications["items"]) == 1 and tail["id"] == ALICE and
                bool(tail["requestId"]), "application cache emits a composite cursor")
        continued = read_cache(driver, collection="outgoing", limit=1,
                               afterId=tail["id"], afterRequestId=tail["requestId"])
        require(continued["items"] and continued["items"][0]["requestId"] > tail["requestId"],
                "application cache resumes in key order")

        require(call(driver, 6, "remove", peerId=BOB)["removed"], "commit deletion before held delta")
        effect, = driver.step({"type": "sync_friends", "requestId": "held"})
        status, body = driver.http("phone", effect["path"], effect["body"])
        require(status == 200 and json.loads(effect["body"])["afterRevision"] == published["revision"],
                "incremental page starts at the published revision")
        overfull = json.loads(body)
        overfull["page"]["items"] *= 12
        failed, = driver.step({"type": "http", "operation": effect["operation"],
                               "status": status, "verified": True, "body": json.dumps(overfull)})
        require(failed["type"] == "friend_failed" and failed["code"] == "FRIEND_UNAVAILABLE",
                "an oversized delta is rejected before a cache transaction")
        require(read_cache(driver) == published, "oversized delta left the view and cursor unchanged")
        effect, = driver.step({"type": "sync_friends", "requestId": "interrupted"})
        status, body = driver.http("phone", effect["path"], effect["body"])
        interrupted = driver.step({"type": "network_lost"})
        require(any(event["type"] == "friend_failed" and event["requestId"] == "interrupted"
                    for event in interrupted), "disconnect cancels pending cache work")
        driver.run(interrupted)
        require(not driver.step({"type": "http", "operation": effect["operation"], "status": status,
                                 "verified": True, "body": body}, status=1),
                "disconnected callback cannot advance the checkpoint")

    with connect("phone", ALICE) as reopened:
        require(read_cache(reopened) == published, "reopened view retains the last committed revision")
        effect, = reopened.step({"type": "sync_friends", "requestId": "reopen"})
        require(json.loads(effect["body"])["afterRevision"] == published["revision"],
                "restart resumes from the durable cursor")
        updated, = reopened.run([effect])
        page = read_cache(reopened, limit=1)
        require(updated["revision"] == page["revision"] != published["revision"] and
                page["items"][0]["profile"]["userId"] == OBSERVER and page["next"] is None,
                "first resumed page commits the deletion and preserves the existing friend")

    with connect("observer", OBSERVER) as other:
        require(read_cache(other)["items"] == [] and read_cache(other)["revision"] is None,
                "another account cannot read the owner's cache")

    print("native friend cache verified publication, rejected pages, disconnect and durable resume", flush=True)
