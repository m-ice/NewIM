import Flutter
import NewIMIOS
import OSLog
import UIKit
import UserNotifications
import newim_flutter

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    private let logger = Logger(subsystem: "io.newim.referenceFlutter", category: "notifications")
    private weak var newIMPlugin: NewIMFlutterPlugin?
    private var pushEnabled = false
    private var pushPermission: Bool?
    private var permissionCheck: Task<Void, Never>?
    private var needsRegistration = true
    private var pendingPushToken: Data?
    private var pendingPushTap: [AnyHashable: Any]?
    private var lastPushTap: (identifier: String, date: Date)?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        pushEnabled = Bundle.main.object(forInfoDictionaryKey: "NewIMRequestNotifications") as? String == "YES"
        let notifications = UNUserNotificationCenter.current()
        if pushEnabled { notifications.delegate = self }
        let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
        if launched && pushEnabled {
            Task { @MainActor in
                do {
                    _ = try await notifications.requestAuthorization(options: [.alert, .badge, .sound])
                } catch {
                    logger.error("Notification authorization failed (\((error as NSError).code, privacy: .public))")
                }
                refreshPushPermission()
            }
        }
        return launched
    }

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        let registry = engineBridge.pluginRegistry
        GeneratedPluginRegistrant.register(with: registry)
        guard let plugin = registry.valuePublished(byPlugin: "NewIMFlutterPlugin") as? NewIMFlutterPlugin else { return }
        newIMPlugin = plugin

        needsRegistration = true
        refreshPushPermission()
        if let pendingPushTap {
            plugin.acceptNotification(userInfo: pendingPushTap)
            self.pendingPushTap = nil
        }

        #if DEBUG
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory,
                                                       in: .userDomainMask).first else { return }
        let file = directory.appendingPathComponent("newim-reference-credentials.json")
        guard let configured = try? ReferenceCredentials.read(from: file) else { return }
        do {
            try plugin.setCredentialProvider(gateway: configured.gateway) { request in
                let current = try ReferenceCredentials.read(from: file)
                guard current.account == request.account, current.gateway == configured.gateway else {
                    throw CocoaError(.fileReadNoPermission)
                }
                return .init(bearer: current.bearer,
                             expiresAt: Date(timeIntervalSince1970: Double(current.expires_at_ms) / 1000))
            }
        } catch {
            return
        }
        if !pushEnabled, configured.gateway.scheme == "https", configured.gateway.host == "127.0.0.1",
           configured.push_fixture == true {
            plugin.setAPNsRegistrationAllowed(true)
            plugin.setAPNsDeviceToken(Data([0x10, 0x20]))
        }
        #endif
    }

    override func application(_ application: UIApplication,
                              didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        if pushEnabled, pushPermission != false {
            pendingPushToken = deviceToken
            refreshPushPermission()
        }
        super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    }

    override func application(_ application: UIApplication,
                              didFailToRegisterForRemoteNotificationsWithError error: Error) {
        needsRegistration = true
        logger.error("APNs registration failed (\((error as NSError).code, privacy: .public))")
        super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    }

    func pausePushPermissionCheck() {
        guard pushEnabled else { return }
        permissionCheck?.cancel()
        newIMPlugin?.beginAPNsPermissionCheck()
    }

    func refreshPushPermission() {
        guard pushEnabled else { return }
        pausePushPermissionCheck()
        permissionCheck = Task { @MainActor in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard !Task.isCancelled else { return }
            let allowed: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: allowed = true
            case .denied, .notDetermined: allowed = false
            @unknown default: allowed = false
            }
            pushPermission = allowed
            newIMPlugin?.setAPNsRegistrationAllowed(allowed)
            guard allowed else {
                pendingPushToken = nil
                needsRegistration = true
                return
            }
            if let newIMPlugin, let pendingPushToken {
                newIMPlugin.setAPNsDeviceToken(pendingPushToken)
                self.pendingPushToken = nil
            }
            if needsRegistration {
                needsRegistration = false
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    override func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    override func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        handlePushResponse(response)
    }

    func handlePushResponse(_ response: UNNotificationResponse) {
        let notification = response.notification
        let userInfo = notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              NewIMNotifications.syncMarker(in: userInfo) != nil else { return }
        let identifier = notification.request.identifier
        if let lastPushTap, lastPushTap.identifier == identifier, lastPushTap.date == notification.date {
            return
        }
        lastPushTap = (identifier, notification.date)
        if let newIMPlugin {
            newIMPlugin.acceptNotification(userInfo: userInfo)
        } else {
            pendingPushTap = userInfo
        }
    }
}

#if DEBUG
private struct ReferenceCredentials: Decodable, Sendable {
    let gateway: URL
    let account: String
    let bearer: String
    let expires_at_ms: Int64
    let push_fixture: Bool?

    nonisolated static func read(from file: URL) throws -> Self {
        let data = try Data(contentsOf: file)
        guard data.count <= 16_384 else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}
#endif
