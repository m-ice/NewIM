import Foundation
import XCTest
@testable import NewIMIOS

final class PushTests: XCTestCase {
    func testRegistrationRotatesAndSurvivesRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let origin = try ServerOrigin(XCTUnwrap(URL(string: "https://chat.example.test")))
        var registry = try APNsRegistration(root: root)
        XCTAssertNil(try registry.request(.unregister, origin: origin, bearer: "test_session"))
        let first = try APNsChange(token: Data([0, 16, 255]))
        let put = try XCTUnwrap(registry.request(first, origin: origin, bearer: "test_session"))
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.url?.path, "/api/v1/push/registration")
        XCTAssertEqual(try fields(put), ["provider": "apns", "token": "0010ff"])
        try registry.commit(confirmed(first, status: 200, body: #"{"version":"1"}"#), bearer: "test_session")

        let rotated = try APNsChange(token: Data([16, 255]))
        try registry.commit(confirmed(rotated, status: 200, body: #"{"version":"2"}"#), bearer: "test_session")
        try registry.setDisabled(true)
        var reopened = try APNsRegistration(root: root)
        XCTAssertTrue(reopened.isDisabled)
        let delete = try XCTUnwrap(reopened.request(.unregister, origin: origin, bearer: "test_session"))
        XCTAssertEqual(delete.httpMethod, "DELETE")
        XCTAssertEqual(try fields(delete), ["provider": "apns", "version": "2"])
        XCTAssertThrowsError(try confirmed(.unregister, status: 401))
        XCTAssertEqual(try APNsRegistration(root: root).version, "2")

        try reopened.commit(confirmed(.unregister, status: 204), bearer: "test_session")
        var disabled = try APNsRegistration(root: root)
        XCTAssertNil(disabled.version)
        XCTAssertTrue(disabled.isDisabled)
        try disabled.setDisabled(false)
        XCTAssertFalse(try APNsRegistration(root: root).isDisabled)
    }

    func testUnavailableCleanupEmitsOnceAndRemainsDisabledAfterClosing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://chat.example.test"))
        let origin = try ServerOrigin(url)
        let account = "ios_account"
        let directory = origin.accountDirectory(under: root, account: account)
        let native = try NativeBridge(root: directory, account: account)
        let storage = native.root
        try native.close()
        var registration = try APNsRegistration(root: storage)
        try registration.beginPut()

        let session = try NewIMSession(server: url, account: account, storeDirectory: root) { _ in
            throw NewIMError.invalidConfiguration
        }
        try await session.removeAPNsDeviceToken()
        try await session.close()
        var events: [String] = []
        for await event in session.events { events.append(event.type) }
        XCTAssertEqual(events, ["push_cleanup_unconfirmed"])

        let reopened = try APNsRegistration(root: storage)
        XCTAssertTrue(reopened.isDisabled)
        XCTAssertTrue(reopened.hasOutstandingRegistration)

        let restarted = try NewIMSession(server: url, account: account, storeDirectory: root) { _ in
            throw NewIMError.invalidConfiguration
        }
        try await restarted.setAPNsDeviceToken(Data([0x10, 0x22]))
        try await restarted.close()
        var restartedEvents: [String] = []
        for await event in restarted.events { restartedEvents.append(event.type) }
        XCTAssertEqual(restartedEvents, ["push_cleanup_unconfirmed"])
    }

    func testLostRegistrationReplyKeepsUnconfirmedStateAcrossReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = try ServerOrigin(XCTUnwrap(URL(string: "https://chat.example.test")))
        var registry = try APNsRegistration(root: root)
        try registry.beginPut()
        var reopened = try APNsRegistration(root: root)
        XCTAssertTrue(reopened.cleanupIsUncertain(bearer: "test_session"))
        XCTAssertThrowsError(try reopened.request(.unregister, origin: origin, bearer: "test_session"))
        let token = try APNsChange(token: Data([0, 16, 255]))
        try reopened.commit(confirmed(token, status: 200, body: #"{"version":"8"}"#), bearer: "test_session")
        XCTAssertFalse(reopened.cleanupIsUncertain(bearer: "test_session"))
        XCTAssertTrue(reopened.cleanupIsUncertain(bearer: "other_session"))
    }

    func testConfirmedVersionCanBeSavedAfterStorageRecovers() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let unavailable = root.appendingPathExtension("unavailable")
        try fileManager.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            try? fileManager.removeItem(at: root)
            try? fileManager.removeItem(at: unavailable)
        }
        var registration = try APNsRegistration(root: root)
        try registration.beginPut()
        let confirmation = try confirmed(.register("1020"), status: 200, body: #"{"version":"17"}"#)
        try fileManager.moveItem(at: root, to: unavailable)
        XCTAssertThrowsError(try registration.commit(confirmation, bearer: "test_session"))
        XCTAssertTrue(registration.cleanupIsUncertain(bearer: "test_session"))
        try fileManager.moveItem(at: unavailable, to: root)
        try registration.commit(confirmation, bearer: "test_session")
        let restored = try APNsRegistration(root: root)
        XCTAssertEqual(restored.version, "17")
        XCTAssertFalse(restored.cleanupIsUncertain(bearer: "test_session"))
    }

    func testDamagedPreferenceRequiresExplicitEnable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = try ServerOrigin(XCTUnwrap(URL(string: "https://chat.example.test")))
        let token = try APNsChange(token: Data([0x10, 0x22]))
        let file = root.appendingPathComponent("apns-version")
        for damaged in [Data(), Data("{".utf8), Data(repeating: 0x30, count: 257)] {
            try damaged.write(to: file)
            var reopened = try APNsRegistration(root: root)
            XCTAssertTrue(reopened.isDisabled)
            XCTAssertTrue(reopened.hasOutstandingRegistration)
            XCTAssertNil(try reopened.request(token, origin: origin, bearer: "test_session"))
            try reopened.setDisabled(false)
            let enabled = try APNsRegistration(root: root)
            XCTAssertNotNil(try enabled.request(token, origin: origin, bearer: "test_session"))
        }
        try Data("13".utf8).write(to: file)
        let legacy = try APNsRegistration(root: root)
        XCTAssertFalse(legacy.isDisabled)
        XCTAssertEqual(legacy.version, "13")
    }

    func testLogoutPreservesPushPreferenceForNextLogin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://chat.example.test"))
        let origin = try ServerOrigin(url)
        for disabled in [false, true] {
            let account = disabled ? "push_off" : "push_on"
            let session = try NewIMSession(server: url, account: account, storeDirectory: root) { _ in
                throw NewIMError.invalidConfiguration
            }
            if disabled { try await session.removeAPNsDeviceToken() }
            try await session.setAPNsNotificationPermission(false)
            try await session.logout()
            try await session.setAPNsDeviceToken(Data([0x10, 0x22]))
            try await session.resume()
            // The retained system denial still ignores the token before validation.
            try await session.setAPNsDeviceToken(Data())
            try await session.setAPNsNotificationPermission(true)
            try await session.close()

            let directory = origin.accountDirectory(under: root, account: account)
            let native = try NativeBridge(root: directory, account: account)
            defer { try? native.close() }
            XCTAssertEqual(try APNsRegistration(root: native.root).isDisabled, disabled)
        }
    }

    func testRegistrationRequiresARegularFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let localFile = root.appendingPathComponent("fixture")
        try Data("13".utf8).write(to: localFile)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("apns-version"),
                                                   withDestinationURL: localFile)
        XCTAssertThrowsError(try APNsRegistration(root: root))
        XCTAssertEqual(try Data(contentsOf: localFile), Data("13".utf8))
    }

    func testNotificationUsesOnlySyncMarker() async {
        await MainActor.run {
            XCTAssertEqual(NewIMNotifications.syncMarker(in: ["newim": "sync", "aps": ["badge": 99]]), "sync")
            XCTAssertNil(NewIMNotifications.syncMarker(in: ["newim": "message", "conversationId": "room"]))
            XCTAssertNil(NewIMNotifications.syncMarker(in: ["aps": ["badge": 99]]))
        }
    }

    private func fields(_ request: URLRequest) throws -> [String: String] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    private func confirmed(_ change: APNsChange, status: Int, body: String = "") throws -> APNsRegistration.Confirmation {
        try APNsRegistration.confirm(change, response: .init(status: status, body: Data(body.utf8), trace: nil))
    }
}
