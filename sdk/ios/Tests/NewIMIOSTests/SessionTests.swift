import Foundation
import XCTest
@testable import NewIMIOS

final class SessionTests: XCTestCase {
    func testCompiledSessionKeepsOneVerifiedOrigin() throws {
        let origin = try ServerOrigin(XCTUnwrap(URL(string: "https://chat.example.test:9443")))
        let socket = try origin.request(path: "/api/v1/gateway", method: "GET",
                                        bearer: "test_session", socketProtocol: "newim.v1")
        XCTAssertEqual(socket.url?.absoluteString, "wss://chat.example.test:9443/api/v1/gateway")
        XCTAssertEqual(socket.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), "newim.v1")
        XCTAssertEqual(socket.value(forHTTPHeaderField: "Authorization"), "Bearer test_session")

        let http = try origin.request(path: "/api/v1/users/me", method: "GET", bearer: "test_session")
        XCTAssertEqual(http.url?.absoluteString, "https://chat.example.test:9443/api/v1/users/me")
        XCTAssertNil(http.httpBody)
    }

    func testAccountStoreIncludesNormalizedServerOrigin() throws {
        let directory = FileManager.default.temporaryDirectory
        let origin = try ServerOrigin(XCTUnwrap(URL(string: "https://chat.example.test")))
        let equivalent = try ServerOrigin(XCTUnwrap(URL(string: "https://CHAT.example.test:443/")))
        let otherPort = try ServerOrigin(XCTUnwrap(URL(string: "https://chat.example.test:9443")))
        let identity = origin.accountDirectory(under: directory, account: "ios_account")
        XCTAssertEqual(equivalent.accountDirectory(under: directory, account: "ios_account"), identity)
        XCTAssertNotEqual(otherPort.accountDirectory(under: directory, account: "ios_account"), identity)
        XCTAssertNotEqual(origin.accountDirectory(under: directory, account: "other_account"), identity)
    }

    func testLocalReadsRequireAuthenticationAndAClosedSessionCannotBeReused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://chat.example.test"))
        let session = try NewIMSession(server: url, account: "ios_account", storeDirectory: root) { _ in
            throw NewIMError.invalidConfiguration
        }
        do {
            try await session.listConversations(limit: 3)
            XCTFail("cache opened before account verification")
        } catch {
            XCTAssertEqual(error as? NewIMError, .nativeStatus(3))
        }
        try await session.close()
        do {
            try await session.listConversations(limit: 3)
            XCTFail("closed SDK accepted new work")
        } catch {
            XCTAssertEqual(error as? NewIMError, .closed)
        }
    }
}
