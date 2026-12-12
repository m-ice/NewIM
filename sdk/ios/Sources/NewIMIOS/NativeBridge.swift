import Darwin
import Foundation
import NewIMNative

public enum NewIMError: Error, Equatable, Sendable {
    case invalidConfiguration
    case incompatibleNativeLibrary
    case invalidNativeEvent
    case invalidServerResponse
    case closed
    case nativeStatus(Int32)
}

public struct NewIMEvent: Sendable {
    public let type: String
    public let json: Data
}

struct NativeOutput: Decodable {
    let type: String
    let operation: String?
    let cause: String?
    let method: String?
    let path: String?
    let body: String?
    let subprotocol: String?
}

struct NativeResult {
    let status: Int32
    let events: [NewIMEvent]
}

// All access takes place on the session's serialized SDK queue.
final class NativeBridge {
    private static let ok = Int32(NEWIM_NATIVE_OK.rawValue)
    private static let empty = Int32(NEWIM_NATIVE_NO_EVENT.rawValue)
    private static let short = Int32(NEWIM_NATIVE_BUFFER_TOO_SMALL.rawValue)

    let root: URL

    private var handle: newim_native_client = 0
    private var lastTime: UInt64 = 0

    init(root: URL, account: String) throws {
        self.root = try Self.storageRoot(root)
        guard newim_native_abi_version() == NEWIM_NATIVE_ABI_VERSION else {
            throw NewIMError.incompatibleNativeLibrary
        }
        let path = Array(self.root.path.utf8)
        let account = Array(account.utf8)
        let status = path.withUnsafeBufferPointer { path in
            account.withUnsafeBufferPointer { account in
                newim_native_open(path.baseAddress, path.count, account.baseAddress, account.count, &handle)
            }
        }
        guard status == Self.ok else { throw NewIMError.nativeStatus(status) }
    }

    private static func storageRoot(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.pathComponents.contains("..") else {
            throw NewIMError.invalidConfiguration
        }

        // Resolve only aliases returned by the OS. The Rust store checks the full account path.
        let trustedRoots = [FileManager.default.temporaryDirectory, URL(fileURLWithPath: NSHomeDirectory())]
        for trusted in trustedRoots {
            let prefix = trusted.path
            if url.path == prefix || url.path.hasPrefix(prefix + "/") {
                guard let resolved = prefix.withCString({ realpath($0, nil) }) else {
                    throw NewIMError.invalidConfiguration
                }
                defer { free(resolved) }
                let real = String(cString: resolved)
                return URL(fileURLWithPath: real + url.path.dropFirst(prefix.count), isDirectory: true)
            }
        }
        return url
    }

    deinit {
        if handle != 0 { _ = newim_native_close(handle) }
    }

    func close() throws {
        guard handle != 0 else { return }
        let status = newim_native_close(handle)
        guard status == Self.ok else { throw NewIMError.nativeStatus(status) }
        handle = 0
    }

    func submit(_ event: [String: Any]) throws -> NativeResult {
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        lastTime = max(lastTime, now)
        let input = try JSONSerialization.data(withJSONObject: [
            "nowMs": lastTime,
            "random": UInt64.random(in: UInt64.min...UInt64.max),
            "event": event,
        ])
        let status = input.withUnsafeBytes { bytes in
            newim_native_submit(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        return NativeResult(status: status, events: try readEvents())
    }

    private func readEvents() throws -> [NewIMEvent] {
        let decoder = JSONDecoder()
        var events = [NewIMEvent]()
        while true {
            var size = 0
            let measured = newim_native_next(handle, nil, 0, &size)
            if measured == Self.empty { return events }
            guard measured == Self.short else { throw NewIMError.nativeStatus(measured) }
            guard size > 0, size <= Int(NEWIM_NATIVE_MAX_EVENT_BYTES) else {
                throw NewIMError.invalidNativeEvent
            }

            var payload = Data(count: size)
            let status = payload.withUnsafeMutableBytes { bytes in
                newim_native_next(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size)
            }
            guard status == Self.ok else { throw NewIMError.nativeStatus(status) }
            guard size == payload.count else { throw NewIMError.invalidNativeEvent }
            let value = try decoder.decode(NativeOutput.self, from: payload)
            events.append(NewIMEvent(type: value.type, json: payload))
        }
    }
}
