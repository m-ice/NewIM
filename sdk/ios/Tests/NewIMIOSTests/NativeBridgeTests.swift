import Darwin
import Foundation
import XCTest
@testable import NewIMIOS

final class NativeBridgeTests: XCTestCase {
    func testAccountStoreIsExclusiveAndReopens() throws {
        let temporary = FileManager.default.temporaryDirectory
        let name = UUID().uuidString
        let root = temporary.appendingPathComponent(name, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = try NativeBridge(root: root, account: "ios_account")
        let resolved = try XCTUnwrap(temporary.path.withCString { realpath($0, nil) })
        defer { free(resolved) }
        XCTAssertEqual(first.root.path, URL(fileURLWithPath: String(cString: resolved))
            .appendingPathComponent(name, isDirectory: true).path)
        let effect = try first.submit(["type": "network_available"])
        XCTAssertEqual(effect.status, 0)
        XCTAssertEqual(effect.events.map(\.type), ["credentials_required"])

        XCTAssertThrowsError(try NativeBridge(root: root, account: "ios_account")) {
            XCTAssertEqual($0 as? NewIMError, .nativeStatus(3))
        }
        try first.close()
        XCTAssertThrowsError(try NativeBridge(root: root, account: "other_account"))

        let reopened = try NativeBridge(root: root, account: "ios_account")
        let cached = try reopened.submit(["type": "list_conversations", "limit": 5])
        XCTAssertEqual(cached.status, 3)
        XCTAssertTrue(cached.events.isEmpty)
        try reopened.close()
    }

    func testAuxiliaryRejectionCorrelatesWithTheAcceptedCredential() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try NativeBridge(root: root, account: "ios_account")
        let begin = try bridge.submit(["type": "network_available"])
        let request = try XCTUnwrap(begin.events.first)
        let action = try JSONDecoder().decode(NativeOutput.self, from: request.json)
        let operation = try XCTUnwrap(action.operation)
        let expires = UInt64(Date().addingTimeInterval(120).timeIntervalSince1970 * 1000)
        let authenticated = try bridge.submit([
            "type": "credentials", "operation": operation, "account": "ios_account",
            "expiresAtMs": expires, "verified": true,
        ])
        XCTAssertEqual(authenticated.events.map(\.type), ["http"])
        XCTAssertEqual(try bridge.submit(["type": "network_lost"]).status, 0)

        let unchecked = try bridge.submit([
            "type": "credentials_rejected", "operation": operation, "verified": false,
        ])
        XCTAssertEqual(unchecked.status, 1)
        let rejected = try bridge.submit([
            "type": "credentials_rejected", "operation": operation, "verified": true,
        ])
        XCTAssertEqual(rejected.status, 0)
        XCTAssertTrue(rejected.events.isEmpty)

        let retry = try bridge.submit(["type": "network_available"])
        let pending = try XCTUnwrap(retry.events.first)
        let recovery = try JSONDecoder().decode(NativeOutput.self, from: pending.json)
        XCTAssertEqual(recovery.cause, "rejected")
        XCTAssertNotEqual(recovery.operation, operation)
        let stale = try bridge.submit([
            "type": "credentials_rejected", "operation": operation, "verified": true,
        ])
        XCTAssertEqual(stale.status, 1)
        XCTAssertTrue(stale.events.isEmpty)
    }
}
