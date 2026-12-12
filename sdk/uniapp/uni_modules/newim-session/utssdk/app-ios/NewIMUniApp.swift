import CoreFoundation
import Foundation

public enum NewIMUniApp {
    private static let bridge = Bridge()

    public static func open(_ origin: String, _ account: String,
                            _ listener: @escaping (String, String, String) -> Void) -> String {
        bridge.open(origin, account, listener)
    }

    public static func invoke(_ session: String, _ method: String, _ json: String,
                              _ result: @escaping (String) -> Void) {
        bridge.invoke(session, method, json, result)
    }

    public static func provideCredential(_ session: String, _ request: String,
                                         _ bearer: String, _ expiry: String) -> Bool {
        bridge.provide(session, request, bearer, expiry)
    }

    public static func rejectCredential(_ session: String, _ request: String) -> Bool {
        bridge.reject(session, request)
    }

    public static func close(_ session: String) -> Bool {
        bridge.close(session)
    }
}

private final class Bridge: @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let id = UUID().uuidString
        let credentials = UniAppCredentialRequests()
        // The bridge lock guards the listener and logout state.
        var listener: ((String, String, String) -> Void)?
        var loggedOut = false
        @MainActor var sdk: NewIMSession?
        @MainActor var lifecycle: NewIMDeviceLifecycle?
        @MainActor var events: Task<Void, Never>?

        init(_ listener: @escaping (String, String, String) -> Void) {
            self.listener = listener
        }

        func invalidate() {
            listener = nil
            credentials.close()
        }

        @MainActor
        func release() async {
            events?.cancel()
            lifecycle?.stop()
            try? await sdk?.close()
            sdk = nil
            lifecycle = nil
            events = nil
        }
    }

    private enum Failure: String, Error {
        case invalidInput = "invalid_input"
        case unsupportedMethod = "unsupported_method"
    }

    // UTS callbacks enter on a host thread and are invoked only on the main actor.
    private struct Completion: @unchecked Sendable {
        let callback: (String) -> Void
        @MainActor func callAsFunction(_ code: String) { callback(code) }
    }

    private let lock = NSLock()
    private static let accountEvents: Set<String> = [
        "conversation_settings", "conversation_settings_failed", "friend_result", "friend_failed",
        "friends_synced", "cached_friends",
    ]
    private var current: Entry?
    private var commands = 0
    @MainActor private var worker: Task<Void, Never>?

    func open(_ origin: String, _ account: String, _ listener: @escaping (String, String, String) -> Void) -> String {
        let entry = Entry(listener)
        lock.withLock {
            let old = current
            old?.invalidate()
            current = entry
            enqueue {
                await old?.release()
                guard self.isCurrent(entry) else { return }
                do {
                    try await self.start(entry, origin: origin, account: account)
                } catch {
                    self.deliver(entry, "adapter_error", [
                        "type": "adapter_error", "code": Self.code(error),
                    ])
                    _ = self.close(entry.id)
                }
            }
        }
        return entry.id
    }

    func close(_ id: String) -> Bool {
        lock.withLock {
            guard let entry = current, entry.id == id else { return false }
            current = nil
            entry.invalidate()
            enqueue { await entry.release() }
            return true
        }
    }

    func provide(_ id: String, _ request: String, _ bearer: String, _ expiry: String) -> Bool {
        lock.withLock {
            guard let entry = current, entry.id == id, !entry.loggedOut else { return false }
            return entry.credentials.provide(request, bearer: bearer, expiry: expiry)
        }
    }

    func reject(_ id: String, _ request: String) -> Bool {
        lock.withLock {
            guard let entry = current, entry.id == id, !entry.loggedOut else { return false }
            return entry.credentials.reject(request)
        }
    }

    func invoke(_ id: String, _ method: String, _ json: String, _ result: @escaping (String) -> Void) {
        let completion = Completion(callback: result)
        lock.withLock {
            guard let entry = current, entry.id == id, !entry.loggedOut else { return reply(completion, "closed") }
            guard method.utf8.count <= 32, json.utf8.count <= 256 * 1024 else {
                return reply(completion, "invalid_input")
            }
            guard commands < 64 else { return reply(completion, "busy") }
            commands += 1
            enqueue {
                let code = await self.perform(entry, method, json)
                self.lock.withLock { self.commands -= 1 }
                completion(self.isCurrent(entry) ? code : "closed")
            }
        }
    }

    private func reply(_ result: Completion, _ code: String) {
        DispatchQueue.main.async { result(code) }
    }

    // Called with the bridge lock held so concurrent callers enter the same FIFO.
    private func enqueue(_ operation: @escaping @MainActor @Sendable () async -> Void) {
        DispatchQueue.main.async {
            let previous = self.worker
            self.worker = Task {
                await previous?.value
                await operation()
            }
        }
    }

    private func isCurrent(_ entry: Entry) -> Bool { lock.withLock { current === entry } }

    @MainActor private func start(_ entry: Entry, origin: String, account: String) async throws {
        guard let server = URL(string: origin) else { throw Failure.invalidInput }
        let provider: NewIMCredentialProvider = { [weak self, weak entry] request in
            guard let self, let entry, self.isCurrent(entry) else { throw CancellationError() }
            return try await entry.credentials.acquire { [weak self, weak entry] id in
                guard let self, let entry else { return }
                DispatchQueue.main.async {
                    guard entry.credentials.isActive(id) else { return }
                    self.deliver(entry, "credential_required", [
                        "type": "credential_required", "request": id, "account": request.account, "cause": request.cause,
                    ])
                }
            }
        }
        let session = try await Task.detached(priority: .userInitiated) {
            let directory: URL
            do {
                directory = try FileManager.default.url(
                    for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
                )
            } catch { throw NewIMError.nativeStatus(6) }
            return try NewIMSession(server: server, account: account, storeDirectory: directory, credentials: provider)
        }.value
        entry.sdk = session
        let lifecycle = NewIMDeviceLifecycle()
        entry.lifecycle = lifecycle
        entry.events = Task { [weak self, weak entry] in
            for await event in session.events {
                guard let self, let entry, !Task.isCancelled else { return }
                self.deliver(entry, event.type, String(decoding: event.json, as: UTF8.self))
            }
        }
        await session.observeLifecycle(lifecycle.events)
        if isCurrent(entry) { lifecycle.start() }
    }

    @MainActor private func deliver(_ entry: Entry, _ type: String, _ fields: [String: String]) {
        if let data = try? JSONSerialization.data(withJSONObject: fields) {
            deliver(entry, type, String(decoding: data, as: UTF8.self))
        }
    }

    @MainActor private func deliver(_ entry: Entry, _ type: String, _ json: String) {
        let listener = lock.withLock {
            current === entry && !(entry.loggedOut && Self.accountEvents.contains(type)) ? entry.listener : nil
        }
        listener?(entry.id, type, json)
    }

    @MainActor private func perform(_ entry: Entry, _ method: String, _ json: String) async -> String {
        guard lock.withLock({ current === entry && !entry.loggedOut }), let sdk = entry.sdk else { return "closed" }
        do {
            guard let args = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                throw Failure.invalidInput
            }
            switch method {
            case "selectConversation": try await sdk.selectConversation(Self.optional(args, "conversationId"))
            case "refreshDirectory": try await sdk.refreshDirectory()
            case "send": try await sdk.send(frame: Self.string(args, "frame"))
            case "resumeSend": try await sdk.resumeSend(clientID: Self.string(args, "clientId"))
            case "dismissSend": try await sdk.dismissSend(clientID: Self.string(args, "clientId"))
            case "listConversations":
                let pinnedFirst = try Self.optionalBoolean(args, "pinnedFirst")
                if args["pinnedFirst"] != nil && pinnedFirst == nil { throw Failure.invalidInput }
                try await sdk.listConversations(
                    after: Self.optional(args, "after"), limit: Self.limit(args),
                    pinnedFirst: pinnedFirst ?? false
                )
            case "getConversationSettings":
                try await sdk.getConversationSettings(requestID: Self.string(args, "requestId"),
                                                      conversationID: Self.string(args, "conversationId"))
            case "updateConversationSettings":
                try await sdk.updateConversationSettings(
                    requestID: Self.string(args, "requestId"), conversationID: Self.string(args, "conversationId"),
                    expectedVersion: Self.string(args, "expectedVersion"), pinned: Self.optionalBoolean(args, "pinned"),
                    muted: Self.optionalBoolean(args, "muted"), draft: Self.optional(args, "draft")
                )
            case "friendRequest":
                guard let request = args["request"] as? [String: Any] else { throw Failure.invalidInput }
                let requestJSON = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
                try await sdk.friendRequest(requestID: Self.string(args, "requestId"), requestJSON: requestJSON)
            case "syncFriends":
                let refresh = try Self.optionalBoolean(args, "refresh")
                if args["refresh"] != nil && refresh == nil { throw Failure.invalidInput }
                try await sdk.syncFriends(requestID: Self.string(args, "requestId"), refresh: refresh ?? false,
                                          limit: Self.limit(args))
            case "listCachedFriends":
                try await sdk.listCachedFriends(
                    requestID: Self.string(args, "requestId"), collection: Self.string(args, "collection"),
                    afterID: Self.optional(args, "afterId"), afterRequestID: Self.optional(args, "afterRequestId"),
                    limit: Self.limit(args)
                )
            case "listMessages":
                try await sdk.listMessages(conversationID: Self.string(args, "conversationId"),
                                           after: Self.optional(args, "after"), limit: Self.limit(args))
            case "listPending": try await sdk.listPending(after: Self.optional(args, "after"), limit: Self.limit(args))
            case "resume": try await sdk.resume()
            case "syncFromNotification": try await sdk.syncFromNotification(marker: Self.string(args, "marker"))
            case "setPushToken": try await sdk.setAPNsDeviceToken(Self.apnsToken(Self.string(args, "token")))
            case "setPushNotificationPermission":
                guard let allowed = args["allowed"] as? NSNumber, CFGetTypeID(allowed) == CFBooleanGetTypeID() else {
                    throw Failure.invalidInput
                }
                try await sdk.setAPNsNotificationPermission(allowed.boolValue)
            case "enablePushRegistration": try await sdk.enableAPNsRegistration()
            case "disablePushRegistration": try await sdk.removeAPNsDeviceToken()
            case "logout":
                lock.withLock { entry.loggedOut = true }
                entry.credentials.close()
                try await sdk.logout()
            default: throw Failure.unsupportedMethod
            }
            return ""
        } catch { return Self.code(error) }
    }

    private static func optional(_ args: [String: Any], _ key: String) throws -> String? {
        guard let value = args[key], !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw Failure.invalidInput }
        return text
    }

    private static func string(_ args: [String: Any], _ key: String) throws -> String {
        guard let text = try optional(args, key) else { throw Failure.invalidInput }
        return text
    }

    private static func optionalBoolean(_ args: [String: Any], _ key: String) throws -> Bool? {
        guard let value = args[key], !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw Failure.invalidInput
        }
        return number.boolValue
    }

    private static func limit(_ args: [String: Any]) throws -> Int {
        guard let number = args["limit"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.int32Value) else { throw Failure.invalidInput }
        return Int(number.int32Value)
    }

    private static func apnsToken(_ text: String) throws -> Data {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 1024, bytes.count.isMultiple(of: 2) else { throw Failure.invalidInput }
        var token = Data()
        for index in stride(from: 0, to: bytes.count, by: 2) {
            guard let byte = UInt8(String(decoding: bytes[index..<index + 2], as: UTF8.self), radix: 16),
                  bytes[index] != 43 else { throw Failure.invalidInput }
            token.append(byte)
        }
        return token
    }

    private static func code(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.rawValue }
        switch error as? NewIMError {
        case .invalidConfiguration, .nativeStatus(1): return "invalid_input"
        case .closed, .nativeStatus(2): return "closed"
        case .nativeStatus(3): return "busy"
        case .nativeStatus(6): return "store_unavailable"
        default: return "internal_failure"
        }
    }
}
