import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {}

final class OpenerScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var didOpen = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard !didOpen, CommandLine.arguments.count == 2,
              let endpoint = URLComponents(string: CommandLine.arguments[1]),
              let url = endpoint.url, endpoint.host == "127.0.0.1",
              endpoint.port != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.scheme == "https" else { return }
        didOpen = true
        UIApplication.shared.open(url)
    }
}
