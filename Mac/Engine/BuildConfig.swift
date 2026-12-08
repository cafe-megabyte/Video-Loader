import Foundation

/// `VideoLoaderConfig.plist` in the bundle: the `mac` section of Config/Config.json (nothing secret, nothing
/// specific to a server: the relay URL is a setting). Defaults apply when the build had no Config.json.
nonisolated struct BuildConfig: Sendable {
    var toolUpdateCheckHours: Int

    static let current: BuildConfig = {
        let dict = Bundle.main.url(forResource: "VideoLoaderConfig", withExtension: "plist")
            .flatMap { NSDictionary(contentsOf: $0) as? [String: Any] } ?? [:]
        return BuildConfig(toolUpdateCheckHours: dict["toolUpdateCheckHours"] as? Int ?? 24)
    }()
}
