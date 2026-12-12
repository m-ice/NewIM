import CryptoKit
import Foundation

struct ServerOrigin: Sendable {
    private let components: URLComponents
    private let storageOrigin: String

    init(_ url: URL) throws {
        guard var origin = URLComponents(url: url, resolvingAgainstBaseURL: false),
              origin.scheme?.lowercased() == "https", let host = origin.host, !host.isEmpty,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.isEmpty || origin.path == "/" else {
            throw NewIMError.invalidConfiguration
        }
        origin.scheme = "https"
        origin.host = host.lowercased()
        if origin.port == 443 { origin.port = nil }
        origin.path = ""
        guard let absolute = origin.url else { throw NewIMError.invalidConfiguration }
        components = origin
        storageOrigin = absolute.absoluteString
    }

    func accountDirectory(under base: URL, account: String) -> URL {
        let identity = storageOrigin + "\n" + account
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent(key, isDirectory: true)
    }

    func request(
        path: String, method: String, body: Data? = nil, bearer: String, socketProtocol: String? = nil
    ) throws -> URLRequest {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        let settings = segments.count == 6 && path.hasPrefix("/api/v1/conversations/") &&
            segments[5] == "settings" && (1...128).contains(segments[4].utf8.count) &&
            segments[4].utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        let allowed = settings
            ? socketProtocol == nil && ((method == "GET" && body == nil) || (method == "PATCH" && body != nil))
            : method != "PATCH" && path.hasPrefix("/api/v1/") && !path.contains("//") &&
                path.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 47 }
        guard allowed,
              !bearer.isEmpty, bearer.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw NewIMError.invalidConfiguration
        }
        var components = components
        components.path = path
        if socketProtocol != nil { components.scheme = "wss" }
        guard let url = components.url else { throw NewIMError.invalidConfiguration }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        if let socketProtocol {
            request.setValue(socketProtocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }
}

class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // A configured origin owns the bearer and the protocol response.
        completionHandler(nil)
    }
}

struct HTTPResponse: Sendable {
    let status: Int
    let body: Data
    let trace: String?
}

struct HTTPTransport: Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    func response(_ request: URLRequest, maximumBytes: Int = 512 * 1024) async throws -> HTTPResponse {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              (100..<600).contains(http.statusCode) else {
            throw NewIMError.invalidServerResponse
        }
        if http.statusCode == 401 {
            let body = if request.url?.path.hasPrefix("/api/v1/friends/") == true {
                (try? await readBody(stream, length: http.expectedContentLength,
                                     limit: min(maximumBytes, 4096))) ?? Data()
            } else {
                Data()
            }
            return HTTPResponse(status: 401, body: body, trace: nil)
        }
        let body = try await readBody(stream, length: http.expectedContentLength, limit: maximumBytes)
        return HTTPResponse(status: http.statusCode, body: body,
                            trace: http.value(forHTTPHeaderField: "X-NewIM-Trace-Id"))
    }

    private func readBody(_ stream: URLSession.AsyncBytes, length: Int64, limit: Int) async throws -> Data {
        guard length <= Int64(limit) else {
            throw NewIMError.invalidServerResponse
        }

        var body = Data()
        if length > 0 { body.reserveCapacity(Int(length)) }
        for try await byte in stream {
            guard body.count < limit else { throw NewIMError.invalidServerResponse }
            body.append(byte)
        }
        return body
    }

    func cancel() { session.invalidateAndCancel() }
}

enum SocketSignal: Sendable {
    case opened(String?)
    case closed(UInt16, String)
    case failed(status: Int?, code: Int)
}

final class SocketTransport: NoRedirect, URLSessionWebSocketDelegate, @unchecked Sendable {
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    let signals: AsyncStream<SocketSignal>
    private let output: AsyncStream<SocketSignal>.Continuation

    init(_ request: URLRequest) {
        (signals, output) = AsyncStream.makeStream(of: SocketSignal.self)
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1024 * 1024
    }

    func start() { task.resume() }

    func stop() {
        output.finish()
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func send(_ body: String) async throws {
        try await task.send(.string(body))
    }

    func receive() async throws -> String {
        guard case .string(let body) = try await task.receive() else {
            throw NewIMError.invalidServerResponse
        }
        return body
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol proto: String?) {
        output.yield(.opened(proto))
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        output.yield(.closed(UInt16(clamping: closeCode.rawValue), reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""))
        output.finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let socket = task as? URLSessionWebSocketTask,
              socket.closeCode == .invalid else { return }
        output.yield(.failed(status: (task.response as? HTTPURLResponse)?.statusCode, code: (error as NSError).code))
        output.finish()
    }
}
