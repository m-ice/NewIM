import Foundation
import UIKit

private struct Fixture: Decodable {
    struct Account: Decodable {
        let account: String
        let bearer: String
        let expiry: String
        let room: String
    }

    let origin: String
    let first: Account
    let second: Account
    let pagingRoom: String
    let peer: String
}

private struct ProbeFailure: Error {
    let step: String
    init(_ step: String) { self.step = step }
}

@MainActor
private final class Scenario {
    private struct Event {
        let session: String
        let type: String
        let body: [String: Any]
    }

    private let fixture: Fixture
    private var events: [Event] = []
    private var overflow = false
    private var active: String?

    init(_ fixture: Fixture) { self.fixture = fixture }

    func run() async throws {
        defer { if let active { _ = closeSession(active) } }
        let first = fixture.first
        let second = fixture.second
        try await checkRetiredHandle(first)
        let original = open(first)
        let refused = try await request(original, first)
        try require(rejectCredential(original, refused), "initial refusal")
        let expired = try await request(original, first)
        try require(!provideCredential(original, expired, first.bearer, "0"), "invalid expiry")
        let authorized = try await request(original, first)
        try require(Set([refused, expired, authorized]).count == 3, "distinct credential requests")
        try require(!provideCredential(original, expired, first.bearer, first.expiry), "late credential")
        try authorize(original, authorized, first)
        try require(!provideCredential(original, authorized, first.bearer, first.expiry), "duplicate credential")

        _ = try await next(original, "ready", renewingWith: first)
        let friend = try await acceptFriend(original)
        let invalid = await command(original, "send", "{\"frame\":12}")
        try require(invalid == "invalid_input", "typed argument")
        let invalidPermission = await command(original, "setPushNotificationPermission", "{\"allowed\":1}")
        try require(invalidPermission == "invalid_input", "typed notification permission")
        try await call(original, "setPushNotificationPermission", ["allowed": false])
        try await call(original, "setPushNotificationPermission", ["allowed": true])
        try await call(original, "getConversationSettings", ["requestId": "1", "conversationId": first.room])
        let initialSettings = try await next(original, "conversation_settings")
        try require(initialSettings.body["requestId"] as? String == "1" &&
                    (initialSettings.body["settings"] as? [String: Any])?["version"] as? String == "0", "initial settings")
        try await call(original, "updateConversationSettings", [
            "requestId": "2", "conversationId": first.room, "expectedVersion": "0",
            "muted": true, "pinned": true, "draft": "iOS 草稿",
        ])
        let savedSettings = try await next(original, "conversation_settings")
        let settings = savedSettings.body["settings"] as? [String: Any]
        try require(savedSettings.body["requestId"] as? String == "2" && settings?["version"] as? String == "1" &&
                    settings?["muted"] as? Bool == true && settings?["draft"] as? String == "iOS 草稿", "versioned draft")
        _ = try await next(original, "ready")
        try await call(original, "selectConversation", ["conversationId": first.room])
        try await call(original, "send", ["frame": frame("uniapp_ios_sent", room: first.room)])
        _ = try await next(original, "send_queued", rejecting: "send_ack")
        let ack = try await next(original, "send_ack")
        try require(ack.body["clientMsgId"] as? String == "uniapp_ios_sent" &&
                    ack.body["conversationSeq"] is String, "durable ACK")

        try await sendPeer(room: first.room)
        var visible = false
        for _ in 0..<3 {
            _ = try await next(original, "messages_changed")
            if try await messages(original, first.room).contains("uniapp_ios_peer") {
                visible = true
                break
            }
        }
        try require(visible, "subscribed peer message")

        let waiting = open(second)
        let obsolete = try await request(waiting, second)
        try require(!closeSession(original), "old handle closed a new session")
        let stale = await command(original, "refreshDirectory", "{}")
        try require(stale == "closed", "old command")
        try require(!provideCredential(original, obsolete, first.bearer, first.expiry), "cross-account credential")
        try require(closeSession(waiting), "close during credential wait")
        try require(!provideCredential(waiting, obsolete, second.bearer, second.expiry), "closed credential")

        let other = open(second)
        try authorize(other, await request(other, second), second)
        _ = try await next(other, "ready", renewingWith: second)
        let isolated = try await friendPage(other, "isolated", "friends")
        try require(isolated["revision"] is NSNull && (isolated["items"] as? [[String: Any]])?.isEmpty == true,
                    "friend account isolation")
        try await call(other, "listConversations", ["limit": 20])
        let directory = try await next(other, "conversations")
        let ids = (directory.body["items"] as? [[String: Any]])?.compactMap { $0["conversationId"] as? String }
        try require(ids == [second.room], "account isolation")
        try require(closeSession(other), "second close")

        let reopened = open(first)
        try authorize(reopened, await request(reopened, first), first)
        _ = try await next(reopened, "ready", renewingWith: first)
        let cached = try await friendPage(reopened, "reopened", "friends")
        let cachedRows = cached["items"] as? [[String: Any]]
        try require(cached["revision"] as? String == friend.revision && cachedRows?.first?["remark"] as? String == "iOS 好友备注",
                    "friend reopen")
        let removed = try await friendRequest(reopened, "remove", ["operation": "remove", "peerId": friend.peer])
        let removedRevision = try await syncFriends(reopened)
        let afterRemoval = try await friendPage(reopened, "removed", "friends")
        try require(removed["removed"] as? Bool == true && removedRevision != friend.revision &&
                    (afterRemoval["items"] as? [[String: Any]])?.isEmpty == true, "friend deletion replay")
        try await call(reopened, "selectConversation", ["conversationId": first.room])
        let recent = try await messages(reopened, first.room)
        try require(recent.contains("uniapp_ios_sent") && recent.contains("uniapp_ios_peer"), "reopen snapshots")
        let invalidOrder = await command(reopened, "listConversations", "{\"limit\":1,\"pinnedFirst\":1}")
        try require(invalidOrder == "invalid_input", "typed conversation order")
        let nullOrder = await command(reopened, "listConversations", "{\"limit\":1,\"pinnedFirst\":null}")
        try require(nullOrder == "invalid_input", "null conversation order")
        try await call(reopened, "listConversations", ["limit": 1])
        let legacy = try await next(reopened, "conversations")
        let defaultRows = legacy.body["items"] as? [[String: Any]]
        try require(defaultRows?.first?["conversationId"] as? String == fixture.pagingRoom &&
                    legacy.body["next"] as? String == fixture.pagingRoom, "legacy first page")
        let wrongCursor = await command(reopened, "listConversations",
            "{\"limit\":1,\"pinnedFirst\":true,\"after\":\"\(fixture.pagingRoom)\"}")
        try require(wrongCursor == "invalid_input", "mixed conversation cursor")
        try await call(reopened, "listConversations", ["limit": 1, "pinnedFirst": false, "after": fixture.pagingRoom])
        let legacyEnd = try await next(reopened, "conversations")
        let lastDefaultRows = legacyEnd.body["items"] as? [[String: Any]]
        try require(lastDefaultRows?.first?["conversationId"] as? String == first.room &&
                    legacyEnd.body["next"] is NSNull, "legacy continuation")

        try await call(reopened, "listConversations", ["limit": 1, "pinnedFirst": true])
        let pinnedPage = try await next(reopened, "conversations")
        let pinned = (pinnedPage.body["items"] as? [[String: Any]])?.first
        let restoredSettings = pinned?["settings"] as? [String: Any]
        try require(restoredSettings?["version"] as? String == "1" &&
                    restoredSettings?["draft"] as? String == "iOS 草稿" &&
                    restoredSettings?["pinned"] as? Bool == true &&
                    pinned?["conversationId"] as? String == first.room, "reopen committed pin and draft")
        guard let after = pinnedPage.body["next"] as? String else { throw ProbeFailure("missing pin cursor") }
        try await call(reopened, "listConversations", ["limit": 1, "pinnedFirst": true, "after": after])
        let ordinary = try await next(reopened, "conversations")
        let ordinaryRows = ordinary.body["items"] as? [[String: Any]]
        try require(ordinaryRows?.first?["conversationId"] as? String == fixture.pagingRoom &&
                    ordinary.body["next"] is NSNull, "pinned continuation")
        try await call(reopened, "logout", [:])
        let resumed = await command(reopened, "resume", "{}")
        try require(resumed == "closed", "resume after logout returned '\(resumed)'")
        let readAfterLogout = await command(reopened, "listPending", "{\"limit\":20}")
        try require(readAfterLogout == "closed", "read after logout")
        let friendAfterLogout = await command(reopened, "listCachedFriends", "{}")
        try require(friendAfterLogout == "closed", "friend read after logout")
    }

    private func acceptFriend(_ id: String) async throws -> (peer: String, revision: String) {
        let invalid = await command(id, "friendRequest", "{\"requestId\":\"invalid\",\"request\":[]}")
        let invalidRefresh = await command(id, "syncFriends", "{\"requestId\":\"invalid\",\"limit\":1,\"refresh\":null}")
        try require(invalid == "invalid_input" && invalidRefresh == "invalid_input", "typed friend arguments")
        let revision = try await syncFriends(id)
        let first = try await friendPage(id, "first_application", "incoming")
        guard first["revision"] as? String == revision,
              let application = (first["items"] as? [[String: Any]])?.first,
              let peer = application["applicantId"] as? String,
              let requestId = application["requestId"] as? String, requestId == "harmony_incoming",
              let cursor = first["next"] as? [String: String] else {
            throw ProbeFailure("initial friend application page")
        }
        let second = try await friendPage(id, "next_application", "incoming", cursor)
        let rows = second["items"] as? [[String: Any]]
        try require(second["revision"] as? String == revision && rows?.first?["requestId"] as? String == "uniapp_other_application",
                    "friend application cursor")
        let accepted = try await friendRequest(id, "accept", [
            "operation": "respond", "applicantId": peer, "requestId": requestId, "decision": "accept",
        ])
        try require((accepted["application"] as? [String: Any])?["state"] as? String == "accepted", "friend approval")
        _ = try await friendRequest(id, "remark", ["operation": "remark", "peerId": peer, "remark": "iOS 好友备注"])
        return (peer, try await syncFriends(id))
    }

    private func friendRequest(_ id: String, _ requestId: String, _ request: [String: String]) async throws -> [String: Any] {
        try await call(id, "friendRequest", ["requestId": requestId, "request": request])
        let reply = try await next(id, "friend_result", rejecting: "friend_failed")
        guard reply.body["requestId"] as? String == requestId, reply.body["operation"] as? String == request["operation"],
              let result = reply.body["result"] as? [String: Any] else { throw ProbeFailure("friend result correlation") }
        return result
    }

    private func syncFriends(_ id: String) async throws -> String {
        for _ in 0..<24 {
            try await call(id, "syncFriends", ["requestId": "friend_sync", "limit": 1])
            let reply = try await next(id, "friends_synced", rejecting: "friend_failed")
            try require(reply.body["requestId"] as? String == "friend_sync", "friend sync correlation")
            if reply.body["hasMore"] as? Bool == false, let revision = reply.body["revision"] as? String {
                return revision
            }
        }
        throw ProbeFailure("friend sync did not finish")
    }

    private func friendPage(_ id: String, _ requestId: String, _ collection: String,
                            _ cursor: [String: String]? = nil) async throws -> [String: Any] {
        var fields: [String: Any] = ["requestId": requestId, "collection": collection, "limit": 1]
        if let cursor {
            fields["afterId"] = cursor["id"]
            fields["afterRequestId"] = cursor["requestId"]
        }
        try await call(id, "listCachedFriends", fields)
        let reply = try await next(id, "cached_friends")
        try require(reply.body["requestId"] as? String == requestId && reply.body["collection"] as? String == collection,
                    "friend cache correlation")
        return reply.body
    }

    private func checkRetiredHandle(_ account: Fixture.Account) async throws {
        let retired = open(account)
        let pending = try await request(retired, account)
        try await call(retired, "logout", [:])
        try require(!provideCredential(retired, pending, account.bearer, account.expiry), "retired credential")
        try require(!rejectCredential(retired, pending), "retired credential refusal")
        let longMethod = await command(retired, String(repeating: "x", count: 33), "{}")
        try require(longMethod == "closed", "oversized method after logout returned '\(longMethod)'")
        let largeBody = await command(retired, "listPending", String(repeating: " ", count: 256 * 1024 + 1))
        try require(largeBody == "closed", "oversized body after logout returned '\(largeBody)'")
        try require(closeSession(retired), "retired handle must close")
    }

    private func open(_ account: Fixture.Account) -> String {
        let id = openSession(fixture.origin, account.account) { [weak self] handle, type, json in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.events.count < 256 else { self.overflow = true; return }
                let body = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                self.events.append(Event(session: handle, type: type, body: body))
            }
        }
        active = id
        events.removeAll()
        return id
    }

    private func request(_ id: String, _ account: Fixture.Account) async throws -> String {
        let event = try await next(id, "credential_required")
        return try credentialRequest(event, for: account)
    }

    private func credentialRequest(_ event: Event, for account: Fixture.Account) throws -> String {
        guard event.body["account"] as? String == account.account,
              let request = event.body["request"] as? String, !request.isEmpty,
              let cause = event.body["cause"] as? String, !cause.isEmpty else { throw ProbeFailure("credential route") }
        return request
    }

    private func authorize(_ id: String, _ request: String, _ account: Fixture.Account) throws {
        try require(provideCredential(id, request, account.bearer, account.expiry), "current credential")
    }

    private func call(_ id: String, _ method: String, _ fields: [String: Any]) async throws {
        let json = try String(decoding: JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        if await command(id, method, json) != "" { throw ProbeFailure("command " + method) }
    }

    private func command(_ id: String, _ method: String, _ json: String) async -> String {
        await withCheckedContinuation { result in
            invokeSession(id, method, json) { result.resume(returning: $0) }
        }
    }

    private func next(_ id: String, _ type: String, rejecting forbidden: String? = nil,
                      renewingWith account: Fixture.Account? = nil, line: Int = #line) async throws -> Event {
        let clock = ContinuousClock()
        // The native HTTP session allows 30 seconds for a resource. Leave time
        // for it to retry once after a cold simulator connects.
        let deadline = clock.now + .seconds(account == nil ? 18 : 50)
        var recent: [String] = []
        while clock.now < deadline {
            try require(!overflow, "event overflow")
            if !events.isEmpty {
                let received = events.removeFirst()
                try require(received.session == id, "event from retired handle")
                try require(received.type != forbidden && received.type != "adapter_error", "unexpected event before " + type)
                if received.type == type { return received }
                if recent.count == 8 { recent.removeFirst() }
                recent.append(received.type)
                if let account, received.type == "credential_required" {
                    try authorize(id, credentialRequest(received, for: account), account)
                }
            } else {
                try await clock.sleep(for: .milliseconds(20))
            }
        }
        throw ProbeFailure("missing \(type) at probe line \(line), recent events: \(recent.joined(separator: ", "))")
    }

    private func messages(_ id: String, _ room: String) async throws -> [String] {
        try await call(id, "listMessages", ["conversationId": room, "limit": 20])
        let event = try await next(id, "messages")
        return (event.body["items"] as? [[String: Any]])?.compactMap { $0["clientMsgId"] as? String } ?? []
    }

    private func frame(_ id: String, room: String) throws -> String {
        let body: [String: Any] = ["clientMsgId": id, "conversationId": room, "version": 1, "type": "text",
                                   "payload": ["text": "uniapp fixture"]]
        let data = try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "kind": "send", "body": body])
        return String(decoding: data, as: UTF8.self)
    }

    private func sendPeer(room: String) async throws {
        guard let url = URL(string: fixture.origin + "/api/v1/messages") else { throw ProbeFailure("peer route") }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("Bearer " + fixture.peer, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Data(frame("uniapp_ios_peer", room: room).utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        try require((response as? HTTPURLResponse)?.statusCode == 200, "peer HTTP send")
    }

    private func require(_ condition: Bool, _ step: String) throws {
        if !condition { throw ProbeFailure(step) }
    }
}

@main
final class NewIMProbeApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = NewIMProbeScene.self
        return configuration
    }
}

final class NewIMProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var started = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UIViewController()
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard !started else { return }
        started = true
        Task { await check() }
    }

    private func check() async {
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let result: String
        do {
            let file = directory.appendingPathComponent("newim-fixture.json")
            let data = try Data(contentsOf: file)
            try FileManager.default.removeItem(at: file)
            let scenario = try Scenario(JSONDecoder().decode(Fixture.self, from: data))
            try await scenario.run()
            result = "NewIM UTS iOS bridge order passed"
        } catch let failure as ProbeFailure {
            result = "NewIM UTS iOS bridge failed: " + failure.step
        } catch {
            result = "NewIM UTS iOS bridge failed: " + String(describing: type(of: error))
        }
        try? result.write(to: directory.appendingPathComponent("newim-result.txt"), atomically: true, encoding: .utf8)
    }
}
