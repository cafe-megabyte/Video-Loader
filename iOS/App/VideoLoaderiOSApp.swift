import SwiftUI
import UIKit
import UserNotifications
import VideoLoaderKit

@main
struct VideoLoaderiOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = PhoneModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { url in model.handle(url) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { try? await DeviceStore.client.registerAPNs(token: hex, environment: APNsEnvironment.current) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NSLog("Video Loader: APNs registration failed: \(error)")
    }

    /// Show notifications while the app is in the foreground too.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    static func registerForPush() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        }
    }
}

/// Which APNs environment the token belongs to (Plan.md, "APNs environment"): simulator → sandbox; on a device the
/// aps-environment from the embedded provisioning profile; without one (App Store/TestFlight) → production.
enum APNsEnvironment {
    static var current: String {
        #if targetEnvironment(simulator)
        return "sandbox"
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return "production" }
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>") else { return "production" }
        let plist = Data(text[start.lowerBound..<end.upperBound].utf8)
        guard let obj = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let ents = obj["Entitlements"] as? [String: Any], let env = ents["aps-environment"] as? String else { return "production" }
        return env == "development" ? "sandbox" : "production"
        #endif
    }
}
