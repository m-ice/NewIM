import Foundation
import XCTest
@testable import NewIMIOS

final class GatewayIntegrationTests: XCTestCase {
    private struct Fixture: Decodable, Sendable {
        let endpoint: URL
        let account: String
        let room: String
        let initial: String
        let renewal: String
        let peer: String
        let expires: TimeInterval
    }

    private struct Timeout: Error, CustomStringConvertible {
        let description: String
    }

    private struct Messages: Decodable {
        struct Item: Decodable, Equatable {
            let clientMsgId: String
            let conversationSeq: String
        }
        let items: [Item]
    }

    private struct Conversations: Decodable {
        struct Item: Decodable {
            let conversationId: String
            let latestSeq: String
        }
        let items: [Item]
    }

    private actor Observations {
        private var events: [NewIMEvent] = []
        private var causes: [String] = []

        func record(_ event: NewIMEvent) { events.append(event) }
        func recordCause(_ cause: String) { causes.append(cause) }
        func credentialCauses() -> [String] { causes }

        func summary() -> [String] {
            events.suffix(12).map { value in
                if value.type == "adapter_error",
                   let fields = (try? JSONSerialization.jsonObject(with: value.json)) as? [String: Any],
                   let status = fields["status"] as? Int {
                    return value.type + " (" + String(status) + ")"
                }
                return value.type
            }
        }

        func take(_ type: String) -> NewIMEvent? {
            guard let index = events.firstIndex(where: { $0.type == type }) else { return nil }
            return events.remove(at: index)
        }
    }

    func testVerifiedGatewaySendReceiveRecoveryAndPushRegistration() async throws {
        guard let data = ProcessInfo.processInfo.environment["NEWIM_IOS_FIXTURE"]?.data(using: .utf8) else {
            throw XCTSkip("run sdk/ios/check.py gateway")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let observations = Observations()
        let session = try NewIMSession(server: fixture.endpoint, account: fixture.account, storeDirectory: root) { request in
            await observations.recordCause(request.cause)
            let renewed = await observations.credentialCauses().contains("rejected")
            let token = renewed ? fixture.renewal : fixture.initial
            return NewIMCredential(bearer: token, expiresAt: Date(timeIntervalSince1970: fixture.expires))
        }
        let reader = Task {
            for await event in session.events { await observations.record(event) }
        }
        defer { reader.cancel() }

        let origin = try ServerOrigin(fixture.endpoint)
        let transport = HTTPTransport()
        defer { transport.cancel() }
        let profileProbe = try origin.request(path: "/api/v1/users/me", method: "GET", bearer: fixture.initial)
        let profile = try await transport.response(profileProbe)
        XCTAssertEqual(profile.status, 200, "system TLS can reach the fixture gateway")

        try await session.selectConversation(fixture.room)
        try await session.setAPNsDeviceToken(Data([0x10, 0x20]))
        try await session.updateConnection(.networkAvailable)
        do {
            _ = try await event("ready", observations)
        } catch {
            let summary = await observations.summary()
            let causes = await observations.credentialCauses()
            let diagnosis = "initial connection events [\(summary.joined(separator: ", "))] " +
                            "credential causes [\(causes.joined(separator: ", "))]"
            print(diagnosis)
            try? await session.close()
            throw Timeout(description: diagnosis)
        }
        _ = try await event("push_registered", observations)
        try await assertMessages(["ios_initial"], session, fixture.room, observations)
        let friendRevision = try await createFriendCache(session, fixture, origin, transport, observations)

        let registrationRoot = origin.accountDirectory(under: root, account: fixture.account)
        try await verifyTokenRotation(session, registrationRoot, fixture.initial, observations)

        let outbound = try wire("ios_outbound", room: fixture.room)
        try await session.send(frame: String(decoding: outbound, as: UTF8.self))
        let ack = try await event("send_ack", observations)
        let ackBody = try XCTUnwrap(JSONSerialization.jsonObject(with: ack.json) as? [String: Any])
        XCTAssertEqual(ackBody["clientMsgId"] as? String, "ios_outbound")
        XCTAssertEqual(ackBody["conversationSeq"] as? String, "2")

        try await peerSend("ios_live", fixture, origin, transport)
        let liveHistory = ["ios_initial", "ios_outbound", "ios_live"]
        try await eventually("gateway WSS message") {
            let messages = try await self.listMessages(session, fixture.room, observations)
            return messages.map(\.clientMsgId) == liveHistory
        }

        // With the conversation deselected, the peer's new message won't arrive over WSS.
        try await session.selectConversation(nil)
        _ = try await event("ready", observations)
        try await peerSend("ios_notification", fixture, origin, transport)
        let beforeTap = try await latestSequence(session, fixture.room, observations)
        XCTAssertEqual(beforeTap, "3")
        try await assertMessages(liveHistory, session, fixture.room, observations)

        let notificationMarker = await MainActor.run {
            NewIMNotifications.syncMarker(in: ["newim": "sync"])
        }
        try await session.syncFromNotification(marker: XCTUnwrap(notificationMarker))
        _ = try await event("ready", observations)
        let afterTap = try await latestSequence(session, fixture.room, observations)
        XCTAssertEqual(afterTap, "4")

        try await session.selectConversation(fixture.room)
        _ = try await event("ready", observations)
        let afterNotification = liveHistory + ["ios_notification"]
        try await assertMessages(afterNotification, session, fixture.room, observations)

        try await session.updateConnection(.networkLost)
        try await peerSend("ios_session_rotate", fixture, origin, transport)
        let revokedProbe = try origin.request(path: "/api/v1/users/me", method: "GET", bearer: fixture.initial)
        try await eventually("old token revocation") {
            let result = try await transport.response(revokedProbe)
            return result.status == 401
        }
        try await session.setAPNsDeviceToken(Data([0x10, 0x21]))
        try await eventually("APNs 401 invalidates offline access") {
            do {
                try await session.listConversations(limit: 10)
                return false
            } catch NewIMError.nativeStatus(3) {
                return true
            }
        }
        _ = try await event("authorization_pending", observations)

        try await session.updateConnection(.networkAvailable)
        _ = try await event("ready", observations)
        _ = try await event("push_registered", observations)
        try await assertMessages(afterNotification + ["ios_session_rotate"], session, fixture.room, observations)
        let causes = await observations.credentialCauses()
        XCTAssertEqual(causes, ["missing", "rejected"])

        try await session.setAPNsNotificationPermission(false)
        _ = try await event("push_unregistered", observations)
        XCTAssertFalse(try APNsRegistration(root: registrationRoot).isDisabled)
        try await session.setAPNsDeviceToken(Data([0x10, 0x23]))
        try await session.setAPNsNotificationPermission(true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let deniedTokenRegistered = await observations.take("push_registered")
        XCTAssertNil(deniedTokenRegistered)
        XCTAssertNil(try APNsRegistration(root: registrationRoot).version)
        try await session.setAPNsDeviceToken(Data([0x10, 0x21]))
        _ = try await event("push_registered", observations)

        try await session.logout()
        try await session.setAPNsDeviceToken(Data([0x10, 0x22]))
        _ = try await event("push_unregistered", observations)
        XCTAssertFalse(try APNsRegistration(root: registrationRoot).isDisabled)

        try await session.resume()
        _ = try await event("ready", observations)
        XCTAssertNil(try APNsRegistration(root: registrationRoot).version)
        try await session.setAPNsDeviceToken(Data([0x10, 0x24]))
        _ = try await event("push_registered", observations)
        XCTAssertNotNil(try APNsRegistration(root: registrationRoot).version)

        try await overlappingLogout(session, registrationRoot, observations)
        _ = try await event("push_unregistered", observations)
        try await session.close()

        let afterLogout = Observations()
        let nextLogin = try NewIMSession(server: fixture.endpoint, account: fixture.account, storeDirectory: root) { request in
            await afterLogout.recordCause(request.cause)
            return NewIMCredential(bearer: fixture.renewal,
                                   expiresAt: min(Date().addingTimeInterval(10), Date(timeIntervalSince1970: fixture.expires)))
        }
        let nextReader = Task {
            for await event in nextLogin.events { await afterLogout.record(event) }
        }
        defer { nextReader.cancel() }
        try await nextLogin.selectConversation(fixture.room)
        try await nextLogin.setAPNsDeviceToken(Data([0x10, 0x22]))
        try await nextLogin.updateConnection(.networkAvailable)
        _ = try await event("ready", afterLogout)
        _ = try await event("push_registered", afterLogout)
        try await verifyFriendCacheAfterReopen(nextLogin, afterLogout, revision: friendRevision)
        try await nextLogin.removeAPNsDeviceToken()
        try await nextLogin.setAPNsDeviceToken(Data([0x10, 0x23]))
        _ = try await event("push_unregistered", afterLogout)
        try await nextLogin.setAPNsNotificationPermission(false)
        try await nextLogin.setAPNsNotificationPermission(true)
        XCTAssertTrue(try APNsRegistration(root: registrationRoot).isDisabled)

        try await nextLogin.logout()
        try await nextLogin.resume()
        _ = try await event("ready", afterLogout)
        try await nextLogin.setAPNsDeviceToken(Data([0x10, 0x25]))
        try await Task.sleep(nanoseconds: 300_000_000)
        let optedOutRegistration = await afterLogout.take("push_registered")
        XCTAssertNil(optedOutRegistration)
        let optedOut = try APNsRegistration(root: registrationRoot)
        XCTAssertTrue(optedOut.isDisabled)
        XCTAssertNil(optedOut.version)

        let beforeExpiry = await afterLogout.credentialCauses()
        try await nextLogin.updateConnection(.networkLost)
        _ = try await event("authorization_pending", afterLogout)
        let afterExpiry = await afterLogout.credentialCauses()
        XCTAssertEqual(afterExpiry, beforeExpiry)
        do {
            try await nextLogin.listCachedFriends(requestID: "expired", collection: "friends", limit: 1)
            XCTFail("expired credentials cannot read the friend cache")
        } catch NewIMError.nativeStatus(3) {}
        try await nextLogin.close()
    }

    private func verifyTokenRotation(
        _ session: NewIMSession, _ root: URL, _ initialBearer: String, _ observations: Observations
    ) async throws {
        let first = try XCTUnwrap(APNsRegistration(root: root).version.flatMap { Int64($0) })
        try await session.setAPNsDeviceToken(Data([0x10, 0x2f]))
        _ = try await event("adapter_error", observations)
        XCTAssertTrue(try APNsRegistration(root: root).cleanupIsUncertain(bearer: initialBearer))
        try await session.setAPNsDeviceToken(Data([0x10, 0x20]))
        _ = try await event("push_registered", observations)
        let latest = try APNsRegistration(root: root)
        XCTAssertEqual(latest.version, String(first + 2))
        XCTAssertFalse(latest.cleanupIsUncertain(bearer: initialBearer))
    }

    private func overlappingLogout(_ session: NewIMSession, _ registrationRoot: URL,
                                   _ observations: Observations) async throws {
        let path = registrationRoot.appendingPathComponent("apns-version")
        let record = try Data(contentsOf: path)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try Data([0]).write(to: path.appendingPathComponent("blocked"))

        let first = Task { try await session.logoutAndWaitForPushCleanup() }
        _ = try await event("adapter_error", observations)
        // Keep the successful response pending until the existing write retry can finish.
        let restore = Task {
            try await Task.sleep(for: .seconds(1))
            try FileManager.default.removeItem(at: path)
            try record.write(to: path, options: .atomic)
        }
        defer { restore.cancel() }
        let later = try await session.logoutAndWaitForPushCleanup()
        try await restore.value
        let earlier = try await first.value
        XCTAssertTrue(earlier, "repeated logout must preserve the first caller's confirmation")
        XCTAssertTrue(later)
        XCTAssertNil(try APNsRegistration(root: registrationRoot).version)
    }

    private func wire(_ clientID: String, room: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "kind": "send",
            "body": [
                "clientMsgId": clientID, "conversationId": room, "version": 1,
                "type": "text", "payload": ["text": "iOS integration message"],
            ],
        ])
    }

    private let friendAccount = "sdk_bridge_bob"
    private let friendRemark = "手机备注"

    private func createFriendCache(
        _ session: NewIMSession, _ fixture: Fixture, _ origin: ServerOrigin,
        _ transport: HTTPTransport, _ observations: Observations
    ) async throws -> String {
        let probe = try origin.request(path: "/api/v1/friends/list", method: "POST",
                                       body: Data("{}".utf8), bearer: "invalid")
        let rejection = try await transport.response(probe)
        XCTAssertEqual(rejection.status, 401)
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: rejection.body) as? [String: Any])
        XCTAssertEqual((failure["error"] as? [String: Any])?["code"] as? String, "AUTH_INVALID_TOKEN")
        let application = "ios_friend_application"
        let applied = try await friend(session, observations, id: "apply", fields: [
            "operation": "apply", "requestId": application, "peerId": friendAccount,
        ])
        XCTAssertEqual((applied["application"] as? [String: Any])?["state"] as? String, "pending")

        let duplicate = try JSONSerialization.data(withJSONObject: [
            "operation": "apply", "requestId": "ios_duplicate_application", "peerId": friendAccount,
        ])
        try await session.friendRequest(requestID: "duplicate_apply", requestJSON: String(decoding: duplicate, as: UTF8.self))
        let denied = try await friendEvent("friend_failed", id: "duplicate_apply", observations)
        XCTAssertEqual(denied["operation"] as? String, "apply")
        XCTAssertEqual(denied["code"] as? String, "FRIEND_APPLICATION_PENDING")

        let body = try JSONSerialization.data(withJSONObject: [
            "applicantId": fixture.account, "requestId": application, "decision": "accept",
        ])
        let approval = try origin.request(path: "/api/v1/friends/applications/respond",
                                          method: "POST", body: body, bearer: fixture.peer)
        let accepted = try await transport.response(approval)
        XCTAssertEqual(accepted.status, 200)
        _ = try await friend(session, observations, id: "remark", fields: [
            "operation": "remark", "peerId": friendAccount, "remark": friendRemark,
        ])
        let revision = try await syncFriends(session, observations)
        let saved = try await cachedFriends(session, observations, id: "before_reopen")
        try assertFriendCache(saved, revision: revision)
        return revision
    }

    private func verifyFriendCacheAfterReopen(
        _ session: NewIMSession, _ observations: Observations, revision: String
    ) async throws {
        let restored = try await cachedFriends(session, observations, id: "after_reopen")
        try assertFriendCache(restored, revision: revision)
        let removed = try await friend(session, observations, id: "remove", fields: [
            "operation": "remove", "peerId": friendAccount,
        ])
        XCTAssertEqual(removed["removed"] as? Bool, true)
        let resumed = try await syncFriends(session, observations)
        XCTAssertEqual(resumed, String(try XCTUnwrap(UInt64(revision)) + 1))
        let view = try await cachedFriends(session, observations, id: "after_remove")
        XCTAssertEqual(view["revision"] as? String, resumed)
        XCTAssertEqual((view["items"] as? [[String: Any]])?.count, 0)
    }

    private func friend(
        _ session: NewIMSession, _ observations: Observations, id: String, fields: [String: String]
    ) async throws -> [String: Any] {
        let json = try JSONSerialization.data(withJSONObject: fields)
        try await session.friendRequest(requestID: id, requestJSON: String(decoding: json, as: UTF8.self))
        let reply = try await friendEvent("friend_result", id: id, observations)
        XCTAssertEqual(reply["operation"] as? String, fields["operation"])
        return try XCTUnwrap(reply["result"] as? [String: Any])
    }

    private func syncFriends(_ session: NewIMSession, _ observations: Observations) async throws -> String {
        for page in 0..<16 {
            let id = "sync_\(page)"
            try await session.syncFriends(requestID: id, limit: 1)
            let progress = try await friendEvent("friends_synced", id: id, observations)
            if progress["hasMore"] as? Bool == false {
                return try XCTUnwrap(progress["revision"] as? String)
            }
        }
        throw Timeout(description: "friend cache did not finish within the fixture page bound")
    }

    private func cachedFriends(
        _ session: NewIMSession, _ observations: Observations, id: String
    ) async throws -> [String: Any] {
        try await session.listCachedFriends(requestID: id, collection: "friends", limit: 1)
        let reply = try await friendEvent("cached_friends", id: id, observations)
        XCTAssertEqual(reply["collection"] as? String, "friends")
        return reply
    }

    private func assertFriendCache(_ view: [String: Any], revision: String) throws {
        XCTAssertEqual(view["revision"] as? String, revision)
        let entries = try XCTUnwrap(view["items"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        let friend = try XCTUnwrap(entries.first)
        XCTAssertEqual((friend["profile"] as? [String: Any])?["userId"] as? String, friendAccount)
        XCTAssertEqual(friend["remark"] as? String, friendRemark)
    }

    private func friendEvent(
        _ type: String, id: String, _ observations: Observations
    ) async throws -> [String: Any] {
        let response = try await event(type, observations)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: response.json) as? [String: Any])
        XCTAssertEqual(fields["requestId"] as? String, id)
        return fields
    }

    private func peerSend(_ clientID: String, _ fixture: Fixture, _ origin: ServerOrigin, _ transport: HTTPTransport) async throws {
        let request = try origin.request(path: "/api/v1/messages", method: "POST",
                                         body: wire(clientID, room: fixture.room), bearer: fixture.peer)
        let response = try await transport.response(request)
        XCTAssertEqual(response.status, 200)
    }

    private func assertMessages(_ expected: [String], _ session: NewIMSession, _ room: String, _ observations: Observations) async throws {
        let messages = try await listMessages(session, room, observations)
        XCTAssertEqual(messages.map(\.clientMsgId), expected)
        XCTAssertEqual(messages.map(\.conversationSeq), expected.indices.map { String($0 + 1) })
    }

    private func listMessages(_ session: NewIMSession, _ room: String, _ observations: Observations) async throws -> [Messages.Item] {
        try await session.listMessages(conversationID: room, limit: 20)
        let result = try await event("messages", observations)
        return try JSONDecoder().decode(Messages.self, from: result.json).items
    }

    private func latestSequence(_ session: NewIMSession, _ room: String, _ observations: Observations) async throws -> String {
        try await session.listConversations(limit: 10)
        let result = try await event("conversations", observations)
        let item = try JSONDecoder().decode(Conversations.self, from: result.json).items.first { $0.conversationId == room }
        return try XCTUnwrap(item).latestSeq
    }

    private func event(_ type: String, _ observations: Observations) async throws -> NewIMEvent {
        var found: NewIMEvent?
        try await eventually(type) {
            found = await observations.take(type)
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func eventually(_ description: String, _ body: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if try await body() { return }
            try await Task.sleep(nanoseconds: 75_000_000)
        }
        throw Timeout(description: "timed out waiting for " + description)
    }
}
