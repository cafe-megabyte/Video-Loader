import CryptoKit
import Foundation
import Observation
import VideoLoaderKit

/// Loads, checks and updates yt-dlp (`yt-dlp_macos.zip`, the only binary exception) and knows the helpers built
/// from source in the bundle (ffmpeg, ffprobe, qjs). Plan.md, "Tools" and "Downloading and updating yt-dlp".
///
/// Layout: ~/Library/Application Support/Video Loader/tools/
///   state.json                       {"main": "<tag>", "alternative": "<tag>", "restoreAlternative": "<tag>"}
///   yt-dlp/<tag>/yt-dlp_macos        unpacked once, the ZIP is deleted afterwards
@Observable
final class ToolManager {
    enum Activity: Equatable {
        case idle
        case checking
        case downloading(version: String, fraction: Double)
        case installing(version: String)
        case failed(String)
    }

    struct State: Codable, Equatable {
        var main: String?
        var alternative: String?
        var lastCheck: Date?
        /// The pinned alternative while this Mac is a LAN client (no yt-dlp then); loaded again as master.
        var restoreAlternative: String?
    }

    private(set) var state = State()
    private(set) var activity: Activity = .idle
    private(set) var availableReleases: [String] = []
    private(set) var ffmpegVersion: String?
    private(set) var quickjsVersion: String?

    let folder: URL
    let helpersFolder: URL
    private let releases = GitHubReleases()
    private var inUse: [String: Int] = [:]
    private var updateTask: Task<Void, Never>?
    /// LAN client: nothing is loaded, and a download still running is thrown away when it ends.
    private(set) var suspended = false

    init(folder: URL = Instance.toolsFolder, helpersFolder: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")) {
        self.folder = folder
        self.helpersFolder = helpersFolder
        loadState()
    }

    // MARK: Paths and versions

    var ytdlpFolder: URL { folder.appendingPathComponent("yt-dlp", isDirectory: true) }
    var stateFile: URL { folder.appendingPathComponent("state.json") }

    func executable(version: String) -> URL {
        ytdlpFolder.appendingPathComponent(version).appendingPathComponent("yt-dlp_macos")
    }

    func isInstalled(_ version: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: executable(version: version).path)
    }

    /// Version for a job: the main one, or the pinned alternative.
    func version(alternative: Bool) -> String? {
        let v = alternative ? state.alternative : state.main
        return v.flatMap { isInstalled($0) ? $0 : nil }
    }

    var isReady: Bool { version(alternative: false) != nil }

    var versions: ToolVersions {
        ToolVersions(ytdlp: version(alternative: false), alternative: version(alternative: true),
                     ffmpeg: ffmpegVersion, quickjs: quickjsVersion)
    }

    var helpersPath: String { helpersFolder.path }

    // MARK: In use (running jobs keep reading from their folder)

    func acquire(_ version: String) { inUse[version, default: 0] += 1 }

    func release(_ version: String) {
        inUse[version, default: 1] -= 1
        if inUse[version] ?? 0 <= 0 { inUse[version] = nil }
        cleanUp()
    }

    // MARK: Start

    /// First start as master (and again after a LAN client was unpaired): load yt-dlp and a remembered alternative;
    /// afterwards check for updates every `toolUpdateCheckHours`.
    func start() {
        suspended = false
        Task { await self.readHelperVersions() }
        guard updateTask == nil else { return }
        updateTask = Task { [weak self] in
            guard let self else { return }
            if !self.isReady { await self.update(force: true) }
            await self.restoreAlternative()
            while !Task.isCancelled {
                let hours = Double(BuildConfig.current.toolUpdateCheckHours)
                let last = self.state.lastCheck ?? .distantPast
                let due = last.addingTimeInterval(hours * 3600)
                if due <= Date() { await self.update(force: false) }
                try? await Task.sleep(for: .seconds(max(60, min(3600, due.timeIntervalSinceNow))))
            }
        }
    }

    func stop() {
        updateTask?.cancel()
        updateTask = nil
    }

    /// Whether anything of yt-dlp is left: a version in the state or anything in the yt-dlp folder (also a half
    /// unpacked `.<version>-<UUID>` folder from an update that was cut off when the app quit).
    var hasLocalYtdlp: Bool {
        if state.main != nil || state.alternative != nil { return true }
        let items = (try? FileManager.default.contentsOfDirectory(atPath: ytdlpFolder.path)) ?? []
        return !items.isEmpty
    }

    /// LAN client: the master runs every job, so this Mac needs no yt-dlp. Removes all versions (a version still
    /// used by an ending process goes when it is released) and remembers a pinned alternative for `start()`.
    /// `atLaunch`: nothing of this process can be unpacking yet, so leftover temporary folders go as well, and the
    /// yt-dlp folder itself once it is empty.
    func removeForClientRole(atLaunch: Bool = false) {
        stop()
        suspended = true
        if let alt = state.alternative { state.restoreAlternative = alt }
        state.main = nil
        state.alternative = nil
        state.lastCheck = nil
        saveState()
        if case .failed = activity { activity = .idle }
        cleanUp(leftovers: atLaunch)
    }

    private func restoreAlternative() async {
        guard !suspended, isReady, let alt = state.restoreAlternative else { return }
        await setAlternative(alt)
        if state.alternative == alt {
            state.restoreAlternative = nil
            saveState()
        }
    }

    // MARK: Update

    /// "Jetzt prüfen" and the periodic check: load the latest release when it is newer.
    func update(force: Bool) async {
        guard !suspended else { return }
        switch activity {
        case .idle, .failed: break
        default: return
        }
        activity = .checking
        do {
            let latest = try await releases.latest()
            state.lastCheck = Date()
            saveState()
            if !suspended, latest.version != state.main || !isInstalled(latest.version) {
                try await install(latest)
                if !suspended {
                    state.main = latest.version
                    saveState()
                }
            }
            activity = .idle
            cleanUp()
        } catch {
            activity = .failed(error.localizedDescription)
        }
        _ = force
    }

    /// Run an update now ("Jetzt prüfen").
    func checkNow() {
        Task { await update(force: true) }
    }

    /// Pins a release as alternative version (never updated automatically). nil removes it.
    func setAlternative(_ version: String?) async {
        guard let version else {
            state.alternative = nil
            saveState()
            cleanUp()
            return
        }
        activity = .checking
        do {
            if !isInstalled(version) {
                let r = try await releases.release(tag: version)
                try await install(r)
            }
            guard !suspended else {
                activity = .idle
                cleanUp()
                return
            }
            state.alternative = version
            saveState()
            activity = .idle
            cleanUp()
        } catch {
            activity = .failed(error.localizedDescription)
        }
    }

    func loadReleaseList() async {
        do {
            availableReleases = try await releases.list().map(\.version)
        } catch {
            availableReleases = []
        }
    }

    /// Download → SHA-256 against SHA2-256SUMS and the API digest → unpack once with ditto → delete the ZIP.
    private func install(_ release: GitHubReleases.Release) async throws {
        guard let asset = release.asset(GitHubReleases.assetName) else {
            throw GitHubReleases.ReleaseError.missingAsset(GitHubReleases.assetName)
        }
        let expected = try await releases.expectedChecksum(release)
        if let digest = asset.sha256, digest != expected {
            throw GitHubReleases.ReleaseError.checksum("SHA2-256SUMS und GitHub-API widersprechen sich")
        }
        try FileManager.default.createDirectory(at: ytdlpFolder, withIntermediateDirectories: true)
        let version = release.version
        activity = .downloading(version: version, fraction: 0)
        let zip = try await Downloader.download(asset.browser_download_url, expectedSize: asset.size) { [weak self] f in
            Task { @MainActor in self?.activity = .downloading(version: version, fraction: f) }
        }
        defer { try? FileManager.default.removeItem(at: zip) }
        activity = .installing(version: version)
        let actual = try await Self.sha256(of: zip)
        guard actual == expected else {
            throw GitHubReleases.ReleaseError.checksum("\(GitHubReleases.assetName): \(actual) statt \(expected)")
        }
        let target = ytdlpFolder.appendingPathComponent(version, isDirectory: true)
        let temp = ytdlpFolder.appendingPathComponent(".\(version)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.removeItem(at: temp)
        let (status, _, err) = try await ChildProcess.run(executable: "/usr/bin/ditto", arguments: ["-x", "-k", zip.path, temp.path])
        guard status == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: "VideoLoader", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Entpacken fehlgeschlagen: \(err)"])
        }
        let exe = temp.appendingPathComponent("yt-dlp_macos")
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: "VideoLoader", code: 2, userInfo: [NSLocalizedDescriptionKey: "Im ZIP fehlt yt-dlp_macos."])
        }
        let check = try await ChildProcess.run(executable: exe.path, arguments: CommandBuilder.versionArguments)
        let reported = String(decoding: check.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard check.status == 0, !reported.isEmpty else {
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: "VideoLoader", code: 3, userInfo: [NSLocalizedDescriptionKey: "yt-dlp \(version) startet nicht: \(check.stderr)"])
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temp, to: target)
    }

    /// Removes version folders that are neither main nor alternative nor used by a running job. Hidden entries
    /// (an update unpacking right now) stay, unless `leftovers` says no unpacking can be running.
    func cleanUp(leftovers: Bool = false) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: ytdlpFolder.path) else { return }
        let keep = Set([state.main, state.alternative].compactMap { $0 }).union(inUse.keys)
        for name in items where (leftovers || !name.hasPrefix(".")) && !keep.contains(name) {
            try? fm.removeItem(at: ytdlpFolder.appendingPathComponent(name))
        }
        if leftovers, (try? fm.contentsOfDirectory(atPath: ytdlpFolder.path))?.isEmpty == true {
            try? fm.removeItem(at: ytdlpFolder)
        }
    }

    // MARK: Helpers in the bundle

    private func readHelperVersions() async {
        let ffmpeg = helpersFolder.appendingPathComponent("ffmpeg").path
        let qjs = helpersFolder.appendingPathComponent("qjs").path
        if let r = try? await ChildProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-version"]) {
            let first = String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").first ?? ""
            ffmpegVersion = first.split(separator: " ").dropFirst(2).first.map(String.init)
        }
        if let r = try? await ChildProcess.run(executable: qjs, arguments: ["-h"]) {
            let text = String(decoding: r.stdout, as: UTF8.self) + r.stderr
            if let line = text.split(separator: "\n").first(where: { $0.contains("version") }) {
                quickjsVersion = line.split(separator: " ").last.map(String.init)
            }
        }
    }

    // MARK: State file

    private func loadState() {
        if let data = try? Data(contentsOf: stateFile), let s = try? JSONDecoder().decode(State.self, from: data) {
            state = s
        }
    }

    private func saveState() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateFile, options: .atomic)
        }
    }

    nonisolated static func sha256(of url: URL) async throws -> String {
        try await Task.detached {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            var hasher = SHA256()
            while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

/// URLSession download with progress.
nonisolated final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<URL, Error>?
    private let progress: @Sendable (Double) -> Void
    private let expectedSize: Int64

    private init(expectedSize: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.expectedSize = expectedSize
        self.progress = progress
    }

    static func download(_ url: URL, expectedSize: Int64, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let d = Downloader(expectedSize: expectedSize, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { c in
            d.continuation = c
            var req = URLRequest(url: url)
            req.setValue("Video-Loader", forHTTPHeaderField: "User-Agent")
            session.downloadTask(with: req).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedSize
        if total > 0 { progress(Double(totalBytesWritten) / Double(total)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            continuation?.resume(throwing: GitHubReleases.ReleaseError.http(code))
            continuation = nil
            return
        }
        // The temporary file disappears after this call: move it.
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            continuation?.resume(returning: dest)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}
