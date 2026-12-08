import Foundation
import Security
import VideoLoaderKit

/// Device token (keychain access group, shared with the Share Extension) and device name/id (App Group)
/// (Plan.md, "Setting up an iPhone").
enum DeviceStore {
    /// BUNDLE_ID_PREFIX from Config/Signing.xcconfig (Info.plist key of the app and of the extension).
    static let idPrefix: String = {
        let value = Bundle.main.object(forInfoDictionaryKey: "VideoLoaderIDPrefix") as? String
        return value.flatMap { $0.isEmpty || $0.contains("$") ? nil : $0 } ?? "local"
    }()
    static let appGroup = "group.\(idPrefix).videoloader"
    static let tokenAccount = "deviceToken"
    static let service = "\(idPrefix).videoloader"

    static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    /// `<Team ID>.<prefix>.videoloader.shared` (AppIdentifierPrefix comes from the Info.plist).
    static var accessGroup: String? {
        guard let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
              !prefix.isEmpty, !prefix.contains("$") else { return nil }
        return prefix + "\(idPrefix).videoloader.shared"
    }

    static var baseURL: URL {
        let dict = Bundle.main.url(forResource: "VideoLoaderConfig", withExtension: "plist")
            .flatMap { NSDictionary(contentsOf: $0) as? [String: Any] } ?? [:]
        return (dict["baseURL"] as? String).flatMap(URL.init(string:)) ?? URL(string: "https://invalid.example")!
    }

    static var longPollSeconds: Int {
        let dict = Bundle.main.url(forResource: "VideoLoaderConfig", withExtension: "plist")
            .flatMap { NSDictionary(contentsOf: $0) as? [String: Any] } ?? [:]
        return dict["longPollSeconds"] as? Int ?? 20
    }

    // MARK: Device id and name

    static var deviceID: String {
        if let id = defaults.string(forKey: "deviceID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "deviceID")
        return id
    }

    /// Name from the iOS settings of the app (UIDevice.name only says "iPhone" since iOS 16).
    static var deviceName: String {
        get { defaults.string(forKey: "deviceName") ?? "iPhone" }
        set { defaults.set(newValue, forKey: "deviceName") }
    }

    static var serverMacName: String? {
        get { defaults.string(forKey: "serverMac") }
        set { defaults.set(newValue, forKey: "serverMac") }
    }

    // MARK: Token

    private static func query(group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tokenAccount,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    static var token: String? {
        for group in [accessGroup, nil] {
            var q = query(group: group)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data {
                return String(data: d, encoding: .utf8)
            }
        }
        return nil
    }

    static func setToken(_ token: String?) {
        for group in [accessGroup, nil] { SecItemDelete(query(group: group) as CFDictionary) }
        guard let token else { return }
        var add = query(group: accessGroup)
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        if SecItemAdd(add as CFDictionary, nil) == errSecMissingEntitlement {
            // Unsigned simulator builds have no keychain group.
            var plain = query(group: nil)
            plain[kSecValueData as String] = Data(token.utf8)
            SecItemAdd(plain as CFDictionary, nil)
        }
    }

    static var client: RelayClient { RelayClient(baseURL: baseURL, token: token) }
    static var isSetUp: Bool { token != nil }
}
