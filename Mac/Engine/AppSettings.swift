import Foundation
import Observation
import VideoLoaderKit

/// User settings of the Mac app (UserDefaults of the instance).
@Observable
final class AppSettings {
    private let defaults: UserDefaults
    let instance: Instance

    /// Stable id of this Mac app instance (LAN client id, Mac id at the relay).
    let macID: String

    var showMenuBarIcon: Bool { didSet { defaults.set(showMenuBarIcon, forKey: "showMenuBarIcon") } }
    var showDockIcon: Bool { didSet { defaults.set(showDockIcon, forKey: "showDockIcon") } }

    var baseFolder: String { didSet { defaults.set(baseFolder, forKey: "baseFolder") } }
    var shareURL: String { didSet { defaults.set(shareURL, forKey: "shareURL") } }
    /// 0 = unlimited.
    var maxConcurrent: Int { didSet { defaults.set(maxConcurrent, forKey: "maxConcurrent") } }
    var languageOrder: [AudioLanguage] {
        didSet { defaults.set(try? JSONEncoder().encode(languageOrder), forKey: "languageOrder") }
    }
    var socketTimeout: Int { didSet { defaults.set(socketTimeout, forKey: "socketTimeout") } }
    /// Origin of the relay, typed in by hand (Settings › Server). "" = no server: the app works on its own.
    var serverURL: String { didSet { defaults.set(serverURL, forKey: "serverURL") } }

    init(instance: Instance = .current) {
        self.instance = instance
        let d = instance.defaults
        defaults = d
        if let id = d.string(forKey: "macID") {
            macID = id
        } else {
            macID = UUID().uuidString
            d.set(macID, forKey: "macID")
        }
        showMenuBarIcon = d.object(forKey: "showMenuBarIcon") as? Bool ?? true
        showDockIcon = d.object(forKey: "showDockIcon") as? Bool ?? true
        baseFolder = d.string(forKey: "baseFolder") ?? instance.defaultBaseFolder
        shareURL = d.string(forKey: "shareURL") ?? ""
        maxConcurrent = d.object(forKey: "maxConcurrent") as? Int ?? 3
        languageOrder = (d.data(forKey: "languageOrder")).flatMap { try? JSONDecoder().decode([AudioLanguage].self, from: $0) }
            ?? AudioLanguage.defaultOrder
        socketTimeout = d.object(forKey: "socketTimeout") as? Int ?? 30
        serverURL = d.string(forKey: "serverURL") ?? ""
        if !showMenuBarIcon && !showDockIcon { showDockIcon = true }
    }

    var masterSettings: MasterSettings {
        MasterSettings(baseFolder: baseFolder, shareURL: shareURL.isEmpty ? nil : shareURL, maxConcurrent: maxConcurrent,
                       languageOrder: languageOrder, socketTimeout: socketTimeout)
    }

    var selector: FormatSelector { FormatSelector(languageOrder: languageOrder) }

    /// The relay origin from `serverURL`, nil when it is empty or not valid.
    var relayURL: URL? { Self.relayURL(from: serverURL) }

    /// An https origin (scheme and host, optional port, no path, query or user). Plain http is accepted only for a
    /// relay on this Mac (127.0.0.1, localhost, [::1]) for local tests. A trailing slash is ignored.
    static func relayURL(from text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty, let c = URLComponents(string: s), let scheme = c.scheme?.lowercased(),
              let host = c.host, !host.isEmpty, c.path.isEmpty, c.query == nil, c.fragment == nil,
              c.user == nil, c.password == nil else { return nil }
        let local = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host.lowercased())
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        return c.url
    }

    // MARK: Generic values for other parts (role, relay state …)

    func string(_ key: String) -> String? { defaults.string(forKey: key) }
    func set(_ value: String?, _ key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
    func data(_ key: String) -> Data? { defaults.data(forKey: key) }
    func set(data: Data?, _ key: String) {
        if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
    func date(_ key: String) -> Date? { defaults.object(forKey: key) as? Date }
    func set(date: Date?, _ key: String) { defaults.set(date, forKey: key) }
}
