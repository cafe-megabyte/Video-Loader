import Foundation

/// The official yt-dlp releases on GitHub (Plan.md, "Downloading and updating yt-dlp").
nonisolated struct GitHubReleases: Sendable {
    static let repo = "yt-dlp/yt-dlp"
    static let assetName = "yt-dlp_macos.zip"
    static let sumsName = "SHA2-256SUMS"

    struct Release: Decodable, Sendable, Hashable, Identifiable {
        let tag_name: String
        let published_at: String?
        let prerelease: Bool?
        let draft: Bool?
        let assets: [Asset]

        var id: String { tag_name }
        var version: String { tag_name }

        func asset(_ name: String) -> Asset? { assets.first { $0.name == name } }
    }

    struct Asset: Decodable, Sendable, Hashable {
        let name: String
        let size: Int64
        let browser_download_url: URL
        /// "sha256:<hex>" (GitHub API), may be missing on old releases.
        let digest: String?

        var sha256: String? {
            guard let d = digest, d.hasPrefix("sha256:") else { return nil }
            return String(d.dropFirst(7)).lowercased()
        }
    }

    enum ReleaseError: Error, LocalizedError {
        case http(Int)
        case missingAsset(String)
        case checksum(String)

        var errorDescription: String? {
            switch self {
            case .http(let c): return "GitHub antwortet mit HTTP \(c)."
            case .missingAsset(let n): return "Im Release fehlt \(n)."
            case .checksum(let m): return "Prüfsumme stimmt nicht: \(m)"
            }
        }
    }

    var session: URLSession = .shared

    private func get(_ path: String) async throws -> Data {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/\(path)")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Video-Loader", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 30
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw ReleaseError.http(code) }
        return data
    }

    func latest() async throws -> Release {
        try await JSONDecoder().decode(Release.self, from: get("releases/latest"))
    }

    func release(tag: String) async throws -> Release {
        try await JSONDecoder().decode(Release.self, from: get("releases/tags/\(tag)"))
    }

    /// Recent releases for the "alternative version" picker.
    func list(count: Int = 40) async throws -> [Release] {
        let all = try await JSONDecoder().decode([Release].self, from: get("releases?per_page=\(count)"))
        return all.filter { $0.draft != true && $0.prerelease != true && $0.asset(Self.assetName) != nil }
    }

    /// Expected SHA-256 from SHA2-256SUMS of the release.
    func expectedChecksum(_ release: Release) async throws -> String {
        guard let sums = release.asset(Self.sumsName) else { throw ReleaseError.missingAsset(Self.sumsName) }
        var req = URLRequest(url: sums.browser_download_url)
        req.setValue("Video-Loader", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw ReleaseError.http(code) }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 2, parts.last.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: "*")) == Self.assetName {
                return String(parts[0]).lowercased()
            }
        }
        throw ReleaseError.missingAsset("\(Self.assetName) in \(Self.sumsName)")
    }
}
