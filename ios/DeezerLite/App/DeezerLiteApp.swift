import CarPlay
import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == "dev.local.deezerlite.downloads" else {
            completionHandler()
            return
        }
        BackgroundDownloadManager.shared.handleBackgroundSession(completionHandler: completionHandler)
    }

    /// Écran de l'iPhone : un délégué de scène en plus, seul moyen de recevoir les raccourcis de l'icône (voir
    /// `QuickAction`). CarPlay garde celui déclaré dans `project.yml`.
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if session.role == .carTemplateApplication {
            let config = UISceneConfiguration(name: "CarPlay", sessionRole: session.role)
            config.sceneClass = CPTemplateApplicationScene.self
            config.delegateClass = CarPlaySceneDelegate.self
            return config
        }
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication { config.delegateClass = PhoneSceneDelegate.self }
        return config
    }
}

/// Raccourci choisi en maintenant l'icône de l'app : au lancement, ou app déjà ouverte.
final class PhoneSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let item = options.shortcutItem { Player.shared.quickAction = QuickAction(rawValue: item.type) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor item: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        Player.shared.quickAction = QuickAction(rawValue: item.type)
        completionHandler(true)
    }
}

@main
struct DeezerLiteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var player = Player.shared

    init() { Self.forgetOldLaunchImages() }

    /// iOS garde des copies de l'écran de démarrage dans les données de l'app et les remontre même après une mise à jour : l'ancien logo
    /// s'affichait juste avant le nouveau. Effacées une fois par version installée (dossier d'iOS non documenté : s'il
    /// change de place, rien ne se passe). Sans effet sur le lancement en
    /// cours, déjà affiché.
    private static func forgetOldLaunchImages() {
        let key = "launch_images_build"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard UserDefaults.standard.string(forKey: key) != build else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: URL.libraryDirectory.appending(path: "SplashBoard"))
            UserDefaults.standard.set(build, forKey: key)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView().environment(player)
        }
    }
}
