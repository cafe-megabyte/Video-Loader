import Foundation

/// Which instance of the app runs. `-instance B` starts a second instance for LAN tests with its own defaults
/// suite, data folder, keychain service, Bonjour name and base folder. The tools are shared (Plan.md, "Second instance").
nonisolated struct Instance: Sendable {
    /// "" for the normal instance, e.g. "B" for `-instance B`.
    let suffix: String

    static let current = Instance(arguments: CommandLine.arguments)

    init(arguments: [String]) {
        var s = ""
        if let i = arguments.firstIndex(of: "-instance"), i + 1 < arguments.count {
            s = arguments[i + 1].filter { $0.isLetter || $0.isNumber }
        }
        suffix = s
    }

    init(suffix: String) { self.suffix = suffix }

    var isDefault: Bool { suffix.isEmpty }

    /// BUNDLE_ID_PREFIX from Config/Signing.xcconfig, via the Info.plist of the bundle this code lives in (the app,
    /// or the test bundle in tests).
    static let idPrefix: String = {
        let value = Bundle(for: BundleToken.self).object(forInfoDictionaryKey: "VideoLoaderIDPrefix") as? String
        return value.flatMap { $0.isEmpty || $0.contains("$") ? nil : $0 } ?? "local"
    }()
    private final class BundleToken {}

    var defaultsSuiteName: String? { isDefault ? nil : "\(Self.idPrefix).videoloader.mac.\(suffix)" }

    var defaults: UserDefaults {
        defaultsSuiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    var keychainService: String { "\(Self.idPrefix).videoloader" + (isDefault ? "" : ".\(suffix)") }

    /// ~/Library/Application Support/Video Loader[-B]/
    var dataFolder: URL {
        Self.applicationSupport.appendingPathComponent(isDefault ? "Video Loader" : "Video Loader-\(suffix)", isDirectory: true)
    }

    /// Shared by all instances: ~/Library/Application Support/Video Loader/tools/
    static var toolsFolder: URL {
        applicationSupport.appendingPathComponent("Video Loader/tools", isDirectory: true)
    }

    var jobsFile: URL { dataFolder.appendingPathComponent("jobs.json") }

    var defaultBaseFolder: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return home + "/Desktop/TMP/yt-dlp" + (isDefault ? "" : "-\(suffix)")
    }

    /// Name shown to other Macs and as job origin.
    var macName: String {
        let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return isDefault ? name : "\(name) (\(suffix))"
    }

    static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}
