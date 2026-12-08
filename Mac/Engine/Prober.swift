import Foundation
import VideoLoaderKit

/// Runs the analysis on the master (Plan.md, "Analysis").
struct Prober {
    let tools: ToolManager
    let settings: AppSettings

    enum ProbeError: Error, LocalizedError {
        case noTool
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noTool: return "yt-dlp ist noch nicht geladen."
            case .failed(let m): return m
            }
        }
    }

    func probe(url: String, alt: Bool) async throws -> ProbeResult {
        guard let version = tools.version(alternative: alt) else { throw ProbeError.noTool }
        let exe = tools.executable(version: version).path
        let builder = CommandBuilder(helpersPath: tools.helpersPath, socketTimeout: settings.socketTimeout)
        let selector = settings.selector
        tools.acquire(version)
        defer { tools.release(version) }

        switch ProbeAssembler.plan(for: url) {
        case .videoAndPlaylist:
            async let v = Self.run(exe, builder.probeArguments(url: url))
            async let p = Self.run(exe, builder.flatPlaylistArguments(url: url))
            let video = try await Self.videoInfo(v, url: url)
            let playlist = try? await Self.playlistInfo(p, url: url)
            return try result(ProbeAssembler.assemble(url: url, video: video, playlist: playlist, selector: selector, alt: alt, ytdlpVersion: version))
        case .playlist:
            let info = try await FormatParser.parse(Self.run(exe, builder.flatPlaylistArguments(url: url)), requestURL: url)
            return try result(assemble(info, url: url, selector: selector, alt: alt, version: version))
        case .video:
            let info = try await FormatParser.parse(Self.run(exe, builder.probeArguments(url: url)), requestURL: url)
            return try result(assemble(info, url: url, selector: selector, alt: alt, version: version))
        }
    }

    private func assemble(_ info: FormatParser.Info, url: String, selector: FormatSelector, alt: Bool, version: String) -> ProbeResult? {
        switch info {
        case .video(let v): return ProbeAssembler.assemble(url: url, video: v, playlist: nil, selector: selector, alt: alt, ytdlpVersion: version)
        case .playlist(let p): return ProbeAssembler.assemble(url: url, video: nil, playlist: p, selector: selector, alt: alt, ytdlpVersion: version)
        }
    }

    private func result(_ r: ProbeResult?) throws -> ProbeResult {
        guard let r else { throw ProbeError.failed("yt-dlp fand nichts zum Laden.") }
        return r
    }

    private static func videoInfo(_ data: Data, url: String) throws -> FormatParser.VideoInfo {
        if case .video(let v) = try FormatParser.parse(data, requestURL: url) { return v }
        throw ProbeError.failed("Keine Formate gefunden.")
    }

    private static func playlistInfo(_ data: Data, url: String) throws -> PlaylistSummary {
        if case .playlist(let p) = try FormatParser.parse(data, requestURL: url) { return p }
        throw ProbeError.failed("Keine Playlist gefunden.")
    }

    /// Runs yt-dlp and returns stdout; on failure the last ERROR line becomes the message.
    nonisolated static func run(_ exe: String, _ args: [String]) async throws -> Data {
        let r = try await ChildProcess.run(executable: exe, arguments: args)
        if r.status == 0, !r.stdout.isEmpty { return r.stdout }
        throw ProbeError.failed(errorMessage(from: r.stderr) ?? "yt-dlp beendet mit Code \(r.status).")
    }

    nonisolated static func errorMessage(from stderr: String) -> String? {
        let lines = stderr.split(separator: "\n").map(String.init)
        if let e = lines.last(where: { $0.hasPrefix("ERROR:") }) {
            return e.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }
        return lines.last
    }
}
