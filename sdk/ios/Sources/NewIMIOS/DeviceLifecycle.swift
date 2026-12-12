import Foundation
import Network
import UIKit

public enum NewIMConnectionEvent: String, Sendable {
    case networkAvailable = "network_available"
    case networkChanged = "network_changed"
    case networkLost = "network_lost"
}

struct LifecycleState {
    private var foreground = false
    private var reachable = false

    mutating func setForeground(_ value: Bool) -> NewIMConnectionEvent? {
        guard foreground != value else { return nil }
        foreground = value
        guard reachable else { return nil }
        return foreground ? .networkAvailable : .networkLost
    }

    mutating func updatePath(reachable available: Bool) -> NewIMConnectionEvent? {
        let previous = reachable
        reachable = available
        guard foreground else { return nil }
        switch (previous, available) {
        case (false, true): return .networkAvailable
        case (true, true): return .networkChanged
        case (true, false): return .networkLost
        case (false, false): return nil
        }
    }
}

/// Publishes UIKit and system network changes in the order received on the main queue.
@MainActor
public final class NewIMDeviceLifecycle {
    public let events: AsyncStream<NewIMConnectionEvent>

    private let continuation: AsyncStream<NewIMConnectionEvent>.Continuation
    private let monitor = NWPathMonitor()
    private var observers: [NSObjectProtocol] = []
    private var state = LifecycleState()
    private var started = false
    private var stopped = false

    public init() {
        (events, continuation) = AsyncStream.makeStream(of: NewIMConnectionEvent.self)
    }

    public func start() {
        guard !started, !stopped else { return }
        started = true

        observe(UIApplication.didBecomeActiveNotification, foreground: true)
        observe(UIApplication.didEnterBackgroundNotification, foreground: false)
        setForeground(UIApplication.shared.applicationState == .active)

        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                if let event = self.state.updatePath(reachable: path.status == .satisfied) {
                    self.continuation.yield(event)
                }
            }
        }
        monitor.start(queue: .main)
    }

    public func stop() {
        guard !stopped else { return }
        setForeground(false)
        stopped = true
        monitor.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        continuation.finish()
    }

    deinit {
        monitor.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        continuation.finish()
    }

    private func observe(_ name: Notification.Name, foreground: Bool) {
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                self?.setForeground(foreground)
            }
        }
        observers.append(token)
    }

    private func setForeground(_ active: Bool) {
        guard !stopped else { return }
        if let event = state.setForeground(active) { continuation.yield(event) }
    }
}
