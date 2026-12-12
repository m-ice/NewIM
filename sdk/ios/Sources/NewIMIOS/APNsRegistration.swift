import CryptoKit
import Darwin
import Foundation
import UIKit
import UserNotifications

@MainActor
public enum NewIMNotifications {
    @discardableResult
    public static func requestAuthorization(
        options: UNAuthorizationOptions = [.alert, .badge, .sound]
    ) async throws -> Bool {
        let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: options)
        if allowed { UIApplication.shared.registerForRemoteNotifications() }
        return allowed
    }

    public static func syncMarker(in userInfo: [AnyHashable: Any]) -> String? {
        guard let marker = userInfo["newim"] as? String, marker == "sync" else { return nil }
        return marker
    }
}

enum APNsChange: Equatable, Sendable {
    case register(String)
    case unregister

    init(token: Data) throws {
        guard !token.isEmpty, token.count <= 512 else { throw NewIMError.invalidConfiguration }
        self = .register(token.map { String(format: "%02x", $0) }.joined())
    }
}

struct APNsRegistration {
    enum Confirmation {
        case registered(String)
        case unregistered
    }

    private struct VersionResponse: Decodable { let version: String }

    private struct Record: Codable {
        var version: String?
        var bearerHash: String?
        var unconfirmedPut = false
        var disabled: Bool?
    }

    static let path = "/api/v1/push/registration"
    private let versionFile: URL
    private var record = Record()
    var version: String? { record.version }
    var isDisabled: Bool { record.disabled == true }
    var hasOutstandingRegistration: Bool { record.unconfirmedPut || version != nil }

    init(root: URL) throws {
        versionFile = root.appendingPathComponent("apns-version")
        let descriptor = open(versionFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 {
            if errno == ENOENT { return }
            throw NewIMError.invalidConfiguration
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw NewIMError.invalidConfiguration
        }
        guard info.st_size <= 256, let data = try file.read(upToCount: 256) else {
            record = Record(unconfirmedPut: true, disabled: true)
            return
        }
        if let saved = try? JSONDecoder().decode(Record.self, from: data),
           saved.version.map(Self.validVersion) != false {
            record = saved
        } else if let oldVersion = String(data: data, encoding: .utf8), Self.validVersion(oldVersion) {
            record.version = oldVersion
        } else {
            record = Record(unconfirmedPut: true, disabled: true)
        }
    }

    func cleanupIsUncertain(bearer: String) -> Bool {
        record.unconfirmedPut || (version != nil && record.bearerHash != Self.fingerprint(bearer))
    }

    mutating func setDisabled(_ disabled: Bool) throws {
        guard isDisabled != disabled else { return }
        var next = record
        next.disabled = disabled
        try write(next)
    }

    mutating func beginPut() throws {
        guard !record.unconfirmedPut else { return }
        var next = record
        next.unconfirmedPut = true
        try write(next)
    }

    func request(_ change: APNsChange, origin: ServerOrigin, bearer: String) throws -> URLRequest? {
        let fields: [String: String]
        let method: String
        switch change {
        case .register(let token):
            guard !isDisabled else { return nil }
            method = "PUT"
            fields = ["provider": "apns", "token": token]
        case .unregister:
            guard !cleanupIsUncertain(bearer: bearer) else { throw NewIMError.invalidConfiguration }
            guard let version else { return nil }
            method = "DELETE"
            fields = ["provider": "apns", "version": version]
        }
        let data = try JSONSerialization.data(withJSONObject: fields)
        return try origin.request(path: Self.path, method: method, body: data, bearer: bearer)
    }

    static func confirm(_ change: APNsChange, response: HTTPResponse) throws -> Confirmation {
        switch change {
        case .register:
            guard response.status == 200,
                  let result = try? JSONDecoder().decode(VersionResponse.self, from: response.body),
                  Self.validVersion(result.version) else {
                throw NewIMError.invalidServerResponse
            }
            return .registered(result.version)
        case .unregister:
            guard response.status == 204 else { throw NewIMError.invalidServerResponse }
            return .unregistered
        }
    }

    mutating func commit(_ confirmation: Confirmation, bearer: String) throws {
        switch confirmation {
        case .registered(let version):
            try write(Record(version: version, bearerHash: Self.fingerprint(bearer), disabled: record.disabled))
        case .unregistered:
            guard !cleanupIsUncertain(bearer: bearer) else { throw NewIMError.invalidServerResponse }
            try write(Record(disabled: record.disabled))
        }
    }

    private mutating func write(_ next: Record) throws {
        let data = try JSONEncoder().encode(next)
        try data.write(to: versionFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        record = next
    }

    private static func fingerprint(_ bearer: String) -> String {
        Data(SHA256.hash(data: Data(bearer.utf8))).base64EncodedString()
    }

    private static func validVersion(_ value: String) -> Bool {
        guard let number = Int64(value), number > 0 else { return false }
        return String(number) == value
    }
}
