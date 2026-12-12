import Foundation

public struct NewIMCredential: Sendable {
    public let bearer: String
    public let expiresAt: Date

    public init(bearer: String, expiresAt: Date) {
        self.bearer = bearer
        self.expiresAt = expiresAt
    }
}

public struct NewIMCredentialRequest: Sendable {
    public let account: String
    public let cause: String
}

public typealias NewIMCredentialProvider =
    @Sendable (NewIMCredentialRequest) async throws -> NewIMCredential

/// A single account session. Native calls and asynchronous completions are serialized by the actor.
public actor NewIMSession {
    public nonisolated let events: AsyncStream<NewIMEvent>

    private struct ProfileResponse: Decodable {
        struct Profile: Decodable { let userId: String }
        let version: Int
        let profile: Profile
    }

    private struct Socket {
        let operation: String
        let authorization: String
        let transport: SocketTransport
        let expectedProtocol: String
        let observer: Task<Void, Never>
        var opened = false
    }

    private struct AuthorizedCredential {
        let operation: String
        let value: NewIMCredential

        var bearer: String { value.bearer }
        var expiresAt: Date { value.expiresAt }
    }

    private struct PushAttempt {
        let change: APNsChange
        let authorization: AuthorizedCredential
        let request: URLRequest
        var stopped = false
        var confirmation: APNsRegistration.Confirmation?
    }

    private let account: String
    private let origin: ServerOrigin
    private let credentials: NewIMCredentialProvider
    private let transport = HTTPTransport()
    private let bridge: NativeBridge
    private let output: AsyncStream<NewIMEvent>.Continuation
    private var registration: APNsRegistration
    private var pushOptOutPending = false
    private var pushLoggedOut = false
    private var pushPermissionAllowed = true
    private var cachedPushToken: APNsChange?
    private var pushDesired: APNsChange? {
        if pushLoggedOut || !pushPermissionAllowed || pushOptOutPending || registration.isDisabled { return .unregister }
        return cachedPushToken
    }
    private var pushSynced: APNsChange?
    private var pushTask: Task<Void, Never>?
    private var pushAttempt: PushAttempt?
    private var pushRetryAt = Date.distantPast
    private var pushCleanupNotified = false
    private var logoutCleanupWaiters: [CheckedContinuation<Bool, Never>] = []
    private var logoutCleanupTimeout: Task<Void, Never>?
    private var retiringCredential: AuthorizedCredential?
    private var credential: AuthorizedCredential?
    private var requests: [String: Task<Void, Never>] = [:]
    private var socket: Socket?
    private var ticker: DispatchSourceTimer?
    private var lifecycle: Task<Void, Never>?
    private var closed = false

    public init(
        server: URL, account: String, storeDirectory: URL, credentials: @escaping NewIMCredentialProvider
    ) throws {
        let origin = try ServerOrigin(server)
        guard storeDirectory.isFileURL else { throw NewIMError.invalidConfiguration }
        let directory = origin.accountDirectory(under: storeDirectory, account: account)
        let bridge = try NativeBridge(root: directory, account: account)
        self.origin = origin
        self.bridge = bridge
        self.account = account
        self.credentials = credentials
        registration = try APNsRegistration(root: bridge.root)
        (events, output) = AsyncStream.makeStream(of: NewIMEvent.self)
    }

    deinit {
        lifecycle?.cancel()
        ticker?.cancel()
        for request in requests.values { request.cancel() }
        socket?.observer.cancel()
        socket?.transport.stop()
        pushTask?.cancel()
        transport.cancel()
        output.finish()
    }

    public func observeLifecycle(_ events: AsyncStream<NewIMConnectionEvent>) {
        guard !closed else { return }
        lifecycle?.cancel()
        lifecycle = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                await self?.receiveLifecycle(event)
            }
        }
    }

    public func updateConnection(_ event: NewIMConnectionEvent) throws {
        guard !closed else { throw NewIMError.closed }
        if ticker == nil {
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                Task { await self?.tick() }
            }
            ticker = timer
            timer.activate()
        }
        try submit(["type": event.rawValue])
    }

    public func selectConversation(_ conversationID: String?) throws {
        try submit(["type": "select_conversation", "conversationId": conversationID as Any? ?? NSNull()])
    }

    public func refreshDirectory() throws { try submit(["type": "refresh_directory"]) }

    public func send(frame: String) throws { try submit(["type": "queue_send", "body": frame]) }

    public func resumeSend(clientID: String) throws {
        try submit(["type": "resume_send", "clientId": clientID])
    }

    public func dismissSend(clientID: String) throws {
        try submit(["type": "dismiss_send", "clientId": clientID])
    }

    public func listConversations(after: String? = nil, limit: Int) throws {
        try list("list_conversations", after: after, limit: limit)
    }

    public func listConversations(after: String? = nil, limit: Int, pinnedFirst: Bool) throws {
        if pinnedFirst {
            var event: [String: Any] = ["type": "list_conversations", "limit": limit, "pinnedFirst": true]
            if let after { event["after"] = after }
            try submit(event)
        } else {
            try listConversations(after: after, limit: limit)
        }
    }

    public func getConversationSettings(requestID: String, conversationID: String) throws {
        try submit(["type": "get_conversation_settings",
                    "requestId": requestID, "conversationId": conversationID])
    }

    public func updateConversationSettings(
        requestID: String, conversationID: String, expectedVersion: String,
        pinned: Bool? = nil, muted: Bool? = nil, draft: String? = nil
    ) throws {
        var event: [String: Any] = ["type": "update_conversation_settings",
                                    "requestId": requestID, "conversationId": conversationID,
                                    "expectedVersion": expectedVersion]
        if let pinned { event["pinned"] = pinned }
        if let muted { event["muted"] = muted }
        if let draft { event["draft"] = draft }
        try submit(event)
    }

    /// The JSON object uses the native friend operation fields. Results arrive on events.
    public func friendRequest(requestID: String, requestJSON: String) throws {
        guard let request = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8))) as? [String: Any] else {
            throw NewIMError.invalidConfiguration
        }
        try submit(["type": "friend_request", "requestId": requestID, "request": request])
    }

    public func syncFriends(requestID: String, refresh: Bool = false, limit: Int? = nil) throws {
        var event: [String: Any] = ["type": "sync_friends", "requestId": requestID, "refresh": refresh]
        if let limit { event["limit"] = limit }
        try submit(event)
    }

    public func listCachedFriends(
        requestID: String, collection: String, afterID: String? = nil, afterRequestID: String? = nil, limit: Int
    ) throws {
        var event: [String: Any] = ["type": "list_cached_friends", "requestId": requestID,
                                    "collection": collection, "limit": limit]
        if let afterID { event["afterId"] = afterID }
        if let afterRequestID { event["afterRequestId"] = afterRequestID }
        try submit(event)
    }

    public func listMessages(conversationID: String, after: String? = nil, limit: Int) throws {
        try list("list_messages", after: after, limit: limit, conversation: conversationID)
    }

    public func listPending(after: String? = nil, limit: Int) throws {
        try list("list_pending", after: after, limit: limit)
    }

    public func syncFromNotification(marker: String) throws {
        try submit(["type": "notification", "marker": marker])
    }

    public func setAPNsDeviceToken(_ token: Data) throws {
        guard !closed else { throw NewIMError.closed }
        guard !pushLoggedOut, pushPermissionAllowed else { return }
        cachedPushToken = try APNsChange(token: token)
        if pushDesired != .unregister {
            pushRetryAt = .distantPast
            syncAPNs()
        }
    }

    /// Update system notification permission / 同步系统通知授权状态。
    public func setAPNsNotificationPermission(_ allowed: Bool) throws {
        guard !closed, !pushLoggedOut else { throw NewIMError.closed }
        guard pushPermissionAllowed != allowed else { return }
        if !allowed {
            prepareAPNsCleanup()
            cachedPushToken = nil
        }
        pushPermissionAllowed = allowed
        pushCleanupNotified = false
        pushRetryAt = .distantPast
        syncAPNs()
    }

    public func enableAPNsRegistration() throws {
        guard !closed, !pushLoggedOut else { throw NewIMError.closed }
        guard pushOptOutPending || registration.isDisabled else { return }
        try registration.setDisabled(false)
        pushOptOutPending = false
        pushCleanupNotified = false
        pushRetryAt = .distantPast
        syncAPNs()
    }

    public func removeAPNsDeviceToken() throws {
        guard !closed else { throw NewIMError.closed }
        prepareAPNsCleanup()
        pushOptOutPending = true
        defer { syncAPNs() }
        try persistAPNsOptOut()
    }

    public func resume() throws {
        try submit(["type": "resume"])
        finishLogoutCleanup(false)
        pushLoggedOut = false
    }

    public func logout() throws {
        defer { syncAPNs() }
        try beginLogout()
    }

    private func beginLogout() throws {
        guard !closed else { throw NewIMError.closed }
        retiringCredential = retiringCredential ?? pushAttempt?.authorization ?? credential
        credential = nil
        prepareAPNsCleanup()
        pushLoggedOut = true
        cachedPushToken = nil
        try submit(["type": "logout"])
    }

    /// Pending callers share the same cleanup result / 等待中的调用共用同一次退订结果。
    public func logoutAndWaitForPushCleanup() async throws -> Bool {
        if !logoutCleanupWaiters.isEmpty {
            return await withCheckedContinuation { logoutCleanupWaiters.append($0) }
        }
        do { try beginLogout() }
        catch {
            syncAPNs()
            throw error
        }
        return await withCheckedContinuation { completion in
            logoutCleanupWaiters.append(completion)
            logoutCleanupTimeout = Task { [weak self] in
                await self?.waitForLogoutCleanupTimeout()
            }
            syncAPNs()
        }
    }

    private func waitForLogoutCleanupTimeout() async {
        do { try await Task.sleep(for: .seconds(12)) }
        catch { return }
        if !Task.isCancelled { finishLogoutCleanup(false) }
    }

    private func finishLogoutCleanup(_ confirmed: Bool) {
        guard !logoutCleanupWaiters.isEmpty else { return }
        let waiters = logoutCleanupWaiters
        logoutCleanupWaiters.removeAll()
        logoutCleanupTimeout?.cancel()
        logoutCleanupTimeout = nil
        for waiter in waiters { waiter.resume(returning: confirmed) }
    }

    public func close() throws {
        guard !closed else { return }
        try bridge.close()
        reportUnconfirmedPushCleanup()
        finishLogoutCleanup(false)
        closed = true
        credential = nil
        lifecycle?.cancel()
        ticker?.cancel()
        for request in requests.values { request.cancel() }
        requests.removeAll()
        socket?.observer.cancel()
        socket?.transport.stop()
        socket = nil
        pushTask?.cancel()
        pushAttempt = nil
        retiringCredential = nil
        transport.cancel()
        output.finish()
    }

    private func tick() {
        if let credential, credential.expiresAt <= Date() {
            self.credential = nil
            notifyAuthorizationPending()
        }
        deliver(["type": "tick"])
        syncAPNs()
    }

    private func notifyAuthorizationPending() {
        output.yield(NewIMEvent(type: "authorization_pending", json: Data(#"{"type":"authorization_pending"}"#.utf8)))
    }

    private func list(_ type: String, after: String?, limit: Int, conversation: String? = nil) throws {
        var event: [String: Any] = ["type": type, "limit": limit]
        if let after { event["after"] = after }
        if let conversation { event["conversationId"] = conversation }
        try submit(event)
    }

    private func receiveLifecycle(_ event: NewIMConnectionEvent) {
        do { try updateConnection(event) }
        catch { report(error) }
    }

    private func deliver(_ event: [String: Any]) {
        do { try submit(event) }
        catch { report(error) }
    }

    private func report(_ error: Error) {
        guard !closed else { return }
        let status: Int32
        if case NewIMError.nativeStatus(let value) = error { status = value }
        else { status = -1 }
        report(status: status)
    }

    private func report(status: Int32) {
        if let json = try? JSONSerialization.data(withJSONObject: ["type": "adapter_error", "status": status]) {
            output.yield(NewIMEvent(type: "adapter_error", json: json))
        }
    }

    private func submit(_ event: [String: Any]) throws {
        guard !closed else { throw NewIMError.closed }
        let result = try bridge.submit(event)
        for event in result.events { try perform(event) }
        if result.status != 0 { throw NewIMError.nativeStatus(result.status) }
    }

    private func perform(_ event: NewIMEvent) throws {
        let action = try JSONDecoder().decode(NativeOutput.self, from: event.json)
        switch action.type {
        case "credentials_required":
            guard let op = action.operation, let cause = action.cause else {
                throw NewIMError.invalidNativeEvent
            }
            if credential != nil { notifyAuthorizationPending() }
            requestCredentials(op, cause: cause)
        case "http", "metrics":
            guard let method = action.method, let path = action.path, let body = action.body else {
                throw NewIMError.invalidNativeEvent
            }
            requestHTTP(action.operation, method: method, path: path, body: body)
        case "open_socket":
            guard let op = action.operation, let path = action.path, let proto = action.subprotocol else {
                throw NewIMError.invalidNativeEvent
            }
            openSocket(op, path: path, protocol: proto)
        case "subscribe":
            guard let op = action.operation, let body = action.body else {
                throw NewIMError.invalidNativeEvent
            }
            subscribe(op, body: body)
        case "cancel":
            guard let op = action.operation else { throw NewIMError.invalidNativeEvent }
            cancel(op)
        default:
            output.yield(event)
            if event.type == "ready" { syncAPNs() }
        }
    }

    private func requestCredentials(_ op: String, cause: String) {
        credential = nil
        requests[op] = Task { [weak self, account, credentials, transport, origin] in
            do {
                let candidate = try await credentials(NewIMCredentialRequest(account: account, cause: cause))
                let request = try origin.request(path: "/api/v1/users/me", method: "GET", bearer: candidate.bearer)
                let response = try await transport.response(request, maximumBytes: 16 * 1024)
                guard response.status == 200 else {
                    await self?.completeFailure(op, reason: response.status == 401 ? "unauthorized" : "temporary")
                    return
                }
                let profile = try JSONDecoder().decode(ProfileResponse.self, from: response.body)
                guard profile.version == 1, profile.profile.userId == account else {
                    await self?.completeFailure(op, reason: "unauthorized")
                    return
                }
                await self?.completeCredentials(op, candidate)
            } catch {
                await self?.completeFailure(op, reason: "temporary")
            }
        }
    }

    private func completeCredentials(_ op: String, _ candidate: NewIMCredential) {
        guard requests.removeValue(forKey: op) != nil else { return }
        let expires = candidate.expiresAt.timeIntervalSince1970 * 1000
        guard expires > Date().timeIntervalSince1970 * 1000, expires < Double(Int64.max) else {
            fail(op, reason: "expired")
            return
        }
        credential = AuthorizedCredential(operation: op, value: candidate)
        pushSynced = nil
        pushRetryAt = .distantPast
        do {
            try submit(["type": "credentials", "operation": op, "account": account,
                        "verified": true, "expiresAtMs": UInt64(expires)])
        } catch {
            credential = nil
            report(error)
        }
    }

    private func prepareAPNsCleanup() {
        if pushDesired != .unregister { pushCleanupNotified = false }
        if let attempt = pushAttempt, case .register = attempt.change {
            pushAttempt?.stopped = true
        }
        pushRetryAt = .distantPast
    }

    private func persistAPNsOptOut() throws {
        try registration.setDisabled(true)
        pushOptOutPending = false
    }

    private func syncAPNs() {
        if !registration.hasOutstandingRegistration { finishLogoutCleanup(true) }
        let now = Date()
        guard !closed, pushTask == nil, now >= pushRetryAt else { return }
        if pushOptOutPending {
            do { try persistAPNsOptOut() }
            catch {
                retryAPNs(error)
                return
            }
        }
        if let attempt = pushAttempt {
            if let confirmation = attempt.confirmation {
                saveConfirmedAPNs(attempt, confirmation: confirmation)
                return
            }
            let operation = attempt.authorization.operation
            let currentChange = attempt.change == .unregister || attempt.change == pushDesired
            if currentChange, !attempt.stopped, attempt.authorization.expiresAt > now,
               operation == credential?.operation || operation == retiringCredential?.operation {
                sendAPNs(attempt)
                return
            }
        }
        pushAttempt = nil
        if let retiringCredential, retiringCredential.expiresAt <= now {
            reportUnconfirmedPushCleanup()
            self.retiringCredential = nil
        }

        let change: APNsChange
        let authorization: AuthorizedCredential
        if let retiringCredential {
            change = .unregister
            authorization = retiringCredential
        } else {
            guard let credential, credential.expiresAt > now else {
                reportUnconfirmedPushCleanup()
                return
            }
            guard let desired = pushDesired, desired != pushSynced else { return }
            change = desired
            authorization = credential
        }

        do {
            if change == .unregister && registration.cleanupIsUncertain(bearer: authorization.bearer) {
                finishAPNs(change, operation: authorization.operation, event: "push_cleanup_unconfirmed")
                return
            }
            guard let request = try registration.request(change, origin: origin, bearer: authorization.bearer) else {
                finishAPNs(change, operation: authorization.operation, event: nil)
                return
            }
            if case .register = change {
                try registration.beginPut()
                // An unconfirmed PUT may have replaced the last synced token.
                pushSynced = nil
            }
            let attempt = PushAttempt(change: change, authorization: authorization, request: request)
            pushAttempt = attempt
            sendAPNs(attempt)
        } catch {
            retryAPNs(error)
        }
    }

    private func sendAPNs(_ attempt: PushAttempt) {
        let request = attempt.request
        pushTask = Task { [weak self, transport] in
            let response = try? await transport.response(request, maximumBytes: 4 * 1024)
            await self?.completeAPNs(response)
        }
    }

    private func completeAPNs(_ response: HTTPResponse?) {
        pushTask = nil
        guard !closed, let attempt = pushAttempt else { return }
        let operation = attempt.authorization.operation
        if response?.status == 401 {
            pushAttempt = nil
            if operation == retiringCredential?.operation {
                finishAPNs(.unregister, operation: operation, event: "push_cleanup_unconfirmed")
            }
            if operation == credential?.operation {
                credential = nil
                pushSynced = nil
                deliver(["type": "credentials_rejected", "operation": operation, "verified": true])
                notifyAuthorizationPending()
            }
            syncAPNs()
            return
        }

        do {
            guard let response else { throw NewIMError.invalidServerResponse }
            let confirmation = try APNsRegistration.confirm(attempt.change, response: response)
            pushAttempt?.confirmation = confirmation
            saveConfirmedAPNs(attempt, confirmation: confirmation)
        } catch {
            retryAPNs(error)
        }
    }

    private func saveConfirmedAPNs(_ attempt: PushAttempt, confirmation: APNsRegistration.Confirmation) {
        do {
            try registration.commit(confirmation, bearer: attempt.authorization.bearer)
            pushAttempt = nil
            if attempt.stopped {
                pushSynced = nil
                syncAPNs()
                return
            }
            let type = attempt.change == .unregister ? "push_unregistered" :
                pushDesired == attempt.change ? "push_registered" : nil
            finishAPNs(attempt.change, operation: attempt.authorization.operation, event: type)
        } catch {
            retryAPNs(error)
        }
    }

    private func finishAPNs(_ change: APNsChange, operation: String, event: String?) {
        let current = operation == credential?.operation
        let retired = change == .unregister && operation == retiringCredential?.operation
        if current { pushSynced = change }
        if (current || retired), let event {
            if event == "push_cleanup_unconfirmed" { reportUnconfirmedPushCleanup() }
            else { emitPushEvent(event) }
        }
        if retired { retiringCredential = nil }
        syncAPNs()
    }

    private func reportUnconfirmedPushCleanup() {
        guard retiringCredential != nil || pushDesired == .unregister,
              registration.hasOutstandingRegistration else { return }
        if !pushCleanupNotified {
            pushCleanupNotified = true
            emitPushEvent("push_cleanup_unconfirmed")
        }
        finishLogoutCleanup(false)
    }

    private func emitPushEvent(_ event: String) {
        if let json = try? JSONSerialization.data(withJSONObject: ["type": event]) {
            output.yield(NewIMEvent(type: event, json: json))
        }
    }

    private func retryAPNs(_ error: Error) {
        pushRetryAt = Date().addingTimeInterval(5)
        report(error)
    }

    private func requestHTTP(_ op: String?, method: String, path: String, body: String) {
        guard let credential else {
            if let op { fail(op, reason: "unauthorized") }
            return
        }
        let task = Task { [weak self, origin, transport] in
            do {
                let request = try origin.request(path: path, method: method,
                                                 body: method == "GET" ? nil : Data(body.utf8),
                                                 bearer: credential.bearer)
                let response = try await transport.response(request)
                if let op { await self?.completeHTTP(op, response, authorization: credential.operation) }
            } catch {
                if let op { await self?.completeFailure(op, reason: "temporary") }
            }
        }
        if let op { requests[op] = task }
    }

    private func completeHTTP(_ op: String, _ response: HTTPResponse, authorization: String) {
        guard requests.removeValue(forKey: op) != nil else { return }
        let text = String(data: response.body, encoding: .utf8)
        guard let body = response.status == 401 ? (text ?? "") : text else {
            fail(op, reason: "protocol")
            return
        }
        var event: [String: Any] = [
            "type": "http", "operation": op, "verified": true, "status": response.status, "body": body,
        ]
        if let trace = response.trace { event["traceId"] = trace }
        let rejected = response.status == 401 && credential?.operation == authorization
        if rejected { credential = nil }
        deliver(event)
        if rejected { notifyAuthorizationPending() }
    }

    private func completeFailure(_ op: String, reason: String) {
        guard requests.removeValue(forKey: op) != nil else { return }
        fail(op, reason: reason)
    }

    private func fail(_ op: String, reason: String) {
        deliver(["type": "transport_failed", "operation": op, "reason": reason])
    }

    private func openSocket(_ op: String, path: String, protocol proto: String) {
        guard let credential else { fail(op, reason: "unauthorized"); return }
        do {
            let request = try origin.request(path: path, method: "GET", bearer: credential.bearer, socketProtocol: proto)
            if let socket { cancel(socket.operation) }
            let transport = SocketTransport(request)
            let observer = Task { [weak self, signals = transport.signals] in
                for await signal in signals {
                    guard !Task.isCancelled else { return }
                    await self?.socketSignal(op, signal)
                }
            }
            socket = Socket(operation: op, authorization: credential.operation,
                            transport: transport, expectedProtocol: proto, observer: observer)
            transport.start()
        } catch {
            fail(op, reason: "protocol")
        }
    }

    private func socketSignal(_ op: String, _ signal: SocketSignal) {
        guard let current = socket, current.operation == op else { return }
        switch signal {
        case .opened(let proto):
            guard proto == current.expectedProtocol else {
                cancel(op)
                report(status: 1002)
                fail(op, reason: "protocol")
                return
            }
            socket?.opened = true
            deliver(["type": "socket_opened", "operation": op, "verified": true, "subprotocol": current.expectedProtocol])
        case .closed(let code, let reason):
            cancel(op)
            if current.opened {
                let revoked = credential?.operation == current.authorization &&
                    code == 1008 && (reason == "session_revoked" || reason == "device_limit")
                if revoked { credential = nil }
                deliver(["type": "socket_closed", "operation": op, "code": code, "reason": reason])
                if revoked { notifyAuthorizationPending() }
            } else {
                fail(op, reason: "temporary")
            }
        case .failed(let status, let code):
            cancel(op)
            report(status: Int32(clamping: status ?? code))
            let rejected = status == 401 && credential?.operation == current.authorization
            if rejected { credential = nil }
            fail(op, reason: status == 401 ? "unauthorized" : "temporary")
            if rejected { notifyAuthorizationPending() }
        }
    }

    private func subscribe(_ op: String, body: String) {
        guard let socket, socket.operation == op else { return }
        requests[op] = Task { [weak self, transport = socket.transport] in
            do {
                try await transport.send(body)
                await self?.socketSubscribed(op)
                while !Task.isCancelled {
                    let frame = try await transport.receive()
                    await self?.socketFrame(op, frame)
                }
            } catch NewIMError.invalidServerResponse {
                await self?.invalidSocketFrame(op)
            } catch {
                // URLSession's close/completion delegate supplies the status and reason.
            }
        }
    }

    private func socketSubscribed(_ op: String) {
        guard socket?.operation == op else { return }
        deliver(["type": "socket_subscribed", "operation": op])
    }

    private func socketFrame(_ op: String, _ frame: String) {
        guard socket?.operation == op else { return }
        deliver(["type": "frame", "operation": op, "body": frame])
    }

    private func invalidSocketFrame(_ op: String) {
        guard socket?.operation == op else { return }
        cancel(op)
        fail(op, reason: "protocol")
    }

    private func cancel(_ op: String) {
        requests.removeValue(forKey: op)?.cancel()
        if let active = socket, active.operation == op {
            socket = nil
            active.observer.cancel()
            active.transport.stop()
        }
    }
}
