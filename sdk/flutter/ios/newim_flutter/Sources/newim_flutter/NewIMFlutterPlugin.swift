import CoreFoundation
import Flutter
import Foundation
import NewIMIOS

@MainActor
public final class NewIMFlutterPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private static let version = 1
    private let methods: FlutterMethodChannel
    private let events: FlutterEventChannel
    private var worker: Task<Void, Never>?
    private var sink: FlutterEventSink?
    private var account: Account?
    private var authorization: Authorization?
    private var apnsAllowed: Bool?
    private var apnsPermissionCheckPending = false
    private var apnsPermissionGeneration: UInt64 = 0
    private var token: Data?
    private var notificationPending = false
    private var detached = false

    public nonisolated static func register(with registrar: FlutterPluginRegistrar) {
        MainActor.assumeIsolated {
            let plugin = NewIMFlutterPlugin(messenger: registrar.messenger())
            registrar.addMethodCallDelegate(plugin, channel: plugin.methods)
            plugin.events.setStreamHandler(plugin)
            registrar.publish(plugin)
        }
    }

    private init(messenger: FlutterBinaryMessenger) {
        methods = FlutterMethodChannel(name: "io.newim/flutter/session", binaryMessenger: messenger)
        events = FlutterEventChannel(name: "io.newim/flutter/events", binaryMessenger: messenger)
        super.init()
    }

    /// Bind credentials to the HTTPS origin authorized by the host.
    public func setCredentialProvider(
        gateway: URL, provider: @escaping NewIMCredentialProvider
    ) throws {
        authorization = Authorization(origin: try Self.origin(gateway), provider: provider)
    }

    /// Hold cached tokens until the host confirms the current system permission.
    public func beginAPNsPermissionCheck() {
        guard !detached else { return }
        apnsPermissionGeneration &+= 1
        apnsPermissionCheckPending = true
    }

    /// Forward system notification permission to current and future sessions.
    public func setAPNsRegistrationAllowed(_ allowed: Bool) {
        guard !detached, apnsPermissionCheckPending || apnsAllowed != allowed else { return }
        apnsPermissionGeneration &+= 1
        let generation = apnsPermissionGeneration
        apnsPermissionCheckPending = false
        apnsAllowed = allowed
        if !allowed { token = nil }
        let observedAccount = account
        queue {
            guard !self.detached, let account = self.account else { return }
            if !allowed, account === observedAccount {
                await self.auxiliary(account) { try await account.session.setAPNsNotificationPermission(false) }
            } else {
                await self.applyAPNsState(account, generation: generation)
            }
        }
    }

    /// Forward a device token received by the host after notification authorization.
    public func setAPNsDeviceToken(_ value: Data) {
        guard !detached, !apnsPermissionCheckPending, apnsAllowed != false else { return }
        let generation = apnsPermissionGeneration
        token = value
        queue {
            if let account = self.account {
                await self.forwardAPNsToken(account, generation: generation)
            }
        }
    }

    /// Forward the notification tap from the host's notification delegate.
    public func acceptNotification(userInfo: [AnyHashable: Any]) {
        guard NewIMNotifications.syncMarker(in: userInfo) != nil else { return }
        queue {
            self.notificationPending = true
            if let account = self.account { await self.flushNotification(account) }
        }
    }

    public nonisolated func onListen(
        withArguments arguments: Any?, eventSink listener: @escaping FlutterEventSink
    ) -> FlutterError? {
        MainActor.assumeIsolated {
            sink = listener
            listener(["version": Self.version, "type": "stream_ready"])
            return nil
        }
    }

    public nonisolated func onCancel(withArguments arguments: Any?) -> FlutterError? {
        MainActor.assumeIsolated {
            sink = nil
            queue {
                if let account = self.account {
                    try? await self.close(account)
                }
            }
            return nil
        }
    }

    public nonisolated func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        MainActor.assumeIsolated { performCall(call, result: result) }
    }

    private func performCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard !detached else {
            result(channelError("closed"))
            return
        }
        guard let args = call.arguments as? [String: Any] else {
            result(channelError("invalid_input"))
            return
        }
        guard (args["version"] as? Int) == Self.version else {
            result(channelError("unsupported_version"))
            return
        }
        queue {
            do {
                let id = try Self.string(args, "session")
                guard !id.isEmpty, id.utf8.count <= 64 else { throw Failure("invalid_input") }
                let body = try await self.perform(call.method, id, args)
                if !self.detached { result(self.envelope(id, body)) }
            } catch {
                if !self.detached { result(self.channelError(Self.code(error))) }
            }
        }
    }

    public nonisolated func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        MainActor.assumeIsolated {
            detached = true
            sink = nil
            events.setStreamHandler(nil)
            account?.read?.finish(nil)
            queue {
                if let account = self.account { try? await self.close(account) }
                self.authorization = nil
                self.apnsAllowed = nil
                self.apnsPermissionCheckPending = false
                self.token = nil
            }
        }
    }

    private func queue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = worker
        worker = Task {
            await previous?.value
            await operation()
        }
    }

    private func perform(_ method: String, _ id: String, _ args: [String: Any]) async throws -> String? {
        guard !detached else { throw Failure("closed") }
        if method == "open" {
            try await open(id, origin: Self.string(args, "origin"), user: Self.string(args, "account"))
            return nil
        }
        if method == "close" {
            if let account, account.id == id { try await close(account) }
            return nil
        }
        guard let account, account.id == id else { throw Failure("closed") }
        let sdk = account.session
        switch method {
        case "selectConversation": try await sdk.selectConversation(Self.optionalString(args, "conversationId"))
        case "refreshDirectory": try await sdk.refreshDirectory()
        case "getConversationSettings":
            try await sdk.getConversationSettings(requestID: Self.string(args, "requestId"),
                                                  conversationID: Self.string(args, "conversationId"))
        case "updateConversationSettings":
            try await sdk.updateConversationSettings(
                requestID: Self.string(args, "requestId"), conversationID: Self.string(args, "conversationId"),
                expectedVersion: Self.string(args, "expectedVersion"), pinned: Self.optionalBool(args, "pinned"),
                muted: Self.optionalBool(args, "muted"), draft: Self.optionalString(args, "draft"))
        case "friendRequest":
            try await sdk.friendRequest(requestID: Self.string(args, "requestId"),
                                        requestJSON: Self.string(args, "requestJson"))
        case "syncFriends":
            try await sdk.syncFriends(requestID: Self.string(args, "requestId"),
                                      refresh: Self.optionalBool(args, "refresh") ?? false, limit: Self.limit(args))
        case "listCachedFriends":
            try await sdk.listCachedFriends(requestID: Self.string(args, "requestId"),
                                            collection: Self.string(args, "collection"),
                                            afterID: Self.optionalString(args, "afterId"),
                                            afterRequestID: Self.optionalString(args, "afterRequestId"),
                                            limit: Self.limit(args))
        case "send": try await sdk.send(frame: Self.string(args, "frame"))
        case "resumeSend": try await sdk.resumeSend(clientID: Self.string(args, "clientId"))
        case "dismissSend": try await sdk.dismissSend(clientID: Self.string(args, "clientId"))
        case "resume":
            try await sdk.resume()
            await applyAPNsState(account, generation: apnsPermissionGeneration)
        case "logout":
            let wait = args["waitForPushCleanup"]
            if let wait, !(wait is NSNull), CFGetTypeID(wait as CFTypeRef) != CFBooleanGetTypeID() {
                throw Failure("invalid_input")
            }
            account.ready = false
            if wait as? Bool == true {
                guard try await sdk.logoutAndWaitForPushCleanup() else { throw Failure("push_cleanup_unconfirmed") }
            } else {
                try await sdk.logout()
            }
        case "enablePushRegistration": try await sdk.enableAPNsRegistration()
        case "disablePushRegistration": try await sdk.removeAPNsDeviceToken()
        case "syncFromNotification": try await sdk.syncFromNotification(marker: Self.string(args, "marker"))
        case "listConversations":
            return try await read(account, "conversations") {
                try await sdk.listConversations(after: Self.optionalString(args, "after"), limit: Self.limit(args),
                                                pinnedFirst: Self.optionalBool(args, "pinnedFirst") ?? false)
            }
        case "listMessages":
            return try await read(account, "messages") {
                try await sdk.listMessages(conversationID: Self.string(args, "conversationId"),
                                           after: Self.optionalString(args, "after"), limit: Self.limit(args))
            }
        case "listPending":
            return try await read(account, "pending") {
                try await sdk.listPending(after: Self.optionalString(args, "after"), limit: Self.limit(args))
            }
        default: throw Failure("unsupported_method")
        }
        return nil
    }

    private func open(_ id: String, origin: String, user: String) async throws {
        guard account == nil else { throw Failure("busy") }
        guard let server = URL(string: origin) else { throw Failure("invalid_input") }
        let requested = try Self.origin(server)
        guard let authorization, authorization.origin == requested else {
            throw Failure("credentials_unavailable")
        }
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let session = try NewIMSession(
            server: requested, account: user, storeDirectory: root, credentials: authorization.provider
        )
        let opened = Account(id: id, session: session)
        account = opened
        opened.reader = Task { [weak self, weak opened] in
            for await event in session.events {
                guard !Task.isCancelled, let opened else { return }
                self?.receive(opened, event)
            }
        }
        await applyAPNsState(opened, generation: apnsPermissionGeneration)
        await session.observeLifecycle(opened.lifecycle.events)
        opened.lifecycle.start()
    }

    private func applyAPNsState(_ entry: Account, generation: UInt64) async {
        guard !detached, !apnsPermissionCheckPending, generation == apnsPermissionGeneration else { return }
        if let apnsAllowed {
            await auxiliary(entry) { try await entry.session.setAPNsNotificationPermission(apnsAllowed) }
        }
        await forwardAPNsToken(entry, generation: generation)
    }

    private func forwardAPNsToken(_ entry: Account, generation: UInt64) async {
        guard !detached, !apnsPermissionCheckPending, generation == apnsPermissionGeneration,
              apnsAllowed != false, let token else { return }
        await auxiliary(entry) { try await entry.session.setAPNsDeviceToken(token) }
    }

    private func close(_ entry: Account) async throws {
        entry.lifecycle.stop()
        try await entry.session.close()
        entry.reader?.cancel()
        if account === entry { account = nil }
    }

    private func read(_ entry: Account, _ type: String, command: () async throws -> Void) async throws -> String {
        let page = Page(kind: type)
        entry.read = page
        defer { entry.read = nil }
        try await command()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { page.finish(nil) }
        }
        defer { timeout.cancel() }
        guard let body = await page.wait() else {
            try await close(entry)
            throw Failure("invalid_response")
        }
        return body
    }

    private func receive(_ entry: Account, _ event: NewIMEvent) {
        guard !detached, account === entry else { return }
        if event.type == "authorization_pending", !entry.ready { return }
        let body = String(decoding: event.json, as: UTF8.self)
        if let read = entry.read, read.kind == event.type {
            read.finish(body)
            return
        }
        sink?(envelope(entry.id, body))
        if event.type == "ready" {
            entry.ready = true
            queue { await self.flushNotification(entry) }
        } else if event.type == "unavailable" || event.type == "authorization_pending" {
            entry.ready = false
        }
    }

    private func flushNotification(_ entry: Account) async {
        guard notificationPending, account === entry, entry.ready else { return }
        notificationPending = false
        await auxiliary(entry) { try await entry.session.syncFromNotification(marker: "sync") }
    }

    private func auxiliary(_ entry: Account, command: () async throws -> Void) async {
        do {
            try await command()
        } catch {
            if !detached, account === entry {
                sink?(envelope(entry.id, #"{"type":"adapter_error","status":-1}"#))
            }
        }
    }

    private func envelope(_ id: String, _ body: String?) -> [String: Any] {
        ["version": Self.version, "session": id, "body": body as Any? ?? NSNull()]
    }

    private func channelError(_ code: String) -> FlutterError {
        FlutterError(code: code, message: nil, details: nil)
    }

    private static func optionalString(_ args: [String: Any], _ name: String) throws -> String? {
        guard let value = args[name], !(value is NSNull) else { return nil }
        guard let value = value as? String else { throw Failure("invalid_input") }
        return value
    }

    private static func string(_ args: [String: Any], _ name: String) throws -> String {
        guard let value = try optionalString(args, name) else { throw Failure("invalid_input") }
        return value
    }

    private static func optionalBool(_ args: [String: Any], _ name: String) throws -> Bool? {
        guard let value = args[name], !(value is NSNull) else { return nil }
        guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let boolean = value as? Bool else {
            throw Failure("invalid_input")
        }
        return boolean
    }

    private static func limit(_ args: [String: Any]) throws -> Int {
        guard let value = args["limit"] as? Int else { throw Failure("invalid_input") }
        return value
    }

    private static func code(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.code }
        switch error as? NewIMError {
        case .invalidConfiguration, .nativeStatus(1): return "invalid_input"
        case .closed, .nativeStatus(2): return "closed"
        case .nativeStatus(3): return "busy"
        case .nativeStatus(6): return "store_unavailable"
        default: return "internal_failure"
        }
    }

    private static func origin(_ url: URL) throws -> URL {
        guard var value = URLComponents(url: url, resolvingAgainstBaseURL: false),
              value.scheme?.lowercased() == "https", let host = value.host, !host.isEmpty,
              value.user == nil, value.password == nil, value.query == nil, value.fragment == nil,
              value.path.isEmpty || value.path == "/",
              value.port.map({ (1...65535).contains($0) }) != false else {
            throw Failure("invalid_input")
        }
        value.scheme = "https"
        value.host = host.lowercased()
        value.path = ""
        if value.port == 443 { value.port = nil }
        guard let result = value.url else { throw Failure("invalid_input") }
        return result
    }

    private struct Authorization {
        let origin: URL
        let provider: NewIMCredentialProvider
    }

    private struct Failure: Error {
        let code: String
        init(_ code: String) { self.code = code }
    }

    @MainActor
    private final class Account {
        let id: String
        let session: NewIMSession
        let lifecycle = NewIMDeviceLifecycle()
        var reader: Task<Void, Never>?
        var read: Page?
        var ready = false

        init(id: String, session: NewIMSession) {
            self.id = id
            self.session = session
        }
    }

    @MainActor
    private final class Page {
        let kind: String
        private var finished = false
        private var body: String?
        private var continuation: CheckedContinuation<String?, Never>?

        init(kind: String) { self.kind = kind }

        func wait() async -> String? {
            if finished { return body }
            return await withCheckedContinuation { continuation = $0 }
        }

        func finish(_ value: String?) {
            guard !finished else { return }
            finished = true
            body = value
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
