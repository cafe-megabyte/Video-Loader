import Foundation

/// Builds yt-dlp command lines (Plan.md, "Download command"). Paths are passed in, nothing here touches the disk.
public struct CommandBuilder: Sendable {
    /// Output markers parsed by `ProgressParser`.
    public static let progressMarker = "YTP"
    public static let postprocessMarker = "YTM"
    public static let fileMarker = "YTF"

    /// `<Bundle>/Contents/Helpers` – ffmpeg, ffprobe and qjs.
    public var helpersPath: String
    public var socketTimeout: Int

    public init(helpersPath: String, socketTimeout: Int = 30) {
        self.helpersPath = helpersPath
        self.socketTimeout = socketTimeout
    }

    /// yt-dlp only switches on Deno by itself, so QuickJS is always named explicitly.
    public var jsRuntimeArgs: [String] { ["--js-runtimes", "quickjs:\(helpersPath)/qjs"] }

    /// Measurements showed no gain from a cache folder (yt-dlp writes none for YouTube), so it is
    /// `--no-cache-dir`.
    public var cacheArgs: [String] { ["--no-cache-dir"] }

    // MARK: Analysis

    /// Always ignore a yt-dlp configuration file of the user (~/.config/yt-dlp/config …), so that the
    /// results do not depend on it.
    public var configArgs: [String] { ["--ignore-config"] }

    /// `-J --no-playlist` (formats of one video). `--flat-playlist` keeps URLs that still turn out to be a
    /// playlist (channels, …) fast: then only the list comes back instead of every video's formats.
    public func probeArguments(url: String) -> [String] {
        ["-J"] + configArgs + cacheArgs + ["--no-playlist", "--flat-playlist", "--socket-timeout", String(socketTimeout)] + jsRuntimeArgs
            + ["--ffmpeg-location", helpersPath, "--", url]
    }

    /// `-J --flat-playlist` (count and list of a playlist).
    public func flatPlaylistArguments(url: String) -> [String] {
        ["-J"] + configArgs + cacheArgs + ["--flat-playlist", "--yes-playlist", "--socket-timeout", String(socketTimeout)] + jsRuntimeArgs + ["--", url]
    }

    // MARK: Download

    public enum BuildError: Error, LocalizedError, Equatable {
        case invalidChoice
        public var errorDescription: String? { "Die Formatauswahl passt nicht zu den Formaten." }
    }

    /// - Parameters:
    ///   - folder: absolute job folder (`-P`)
    ///   - prefix: "" or "001 - " (playlist position)
    public func downloadArguments(url: String, folder: String, prefix: String, choice: FormatChoice, formats: [Format]) throws -> [String] {
        let video = formats.first { $0.id == choice.videoID }
        let audio = formats.first { $0.id == choice.audioID }
        guard choice.isValid, (choice.videoID == nil || video != nil), (choice.audioID == nil || audio != nil),
              let target = CompatibilityTable.target(video: video, audio: audio)
        else { throw BuildError.invalidChoice }
        return baseDownloadArguments(folder: folder, prefix: prefix) + Self.formatArguments(choice: choice, target: target) + ["--", url]
    }

    func baseDownloadArguments(folder: String, prefix: String) -> [String] {
        configArgs + cacheArgs + [
            "--no-overwrites", "--no-hls-use-mpegts", "--socket-timeout", String(socketTimeout),
            "--no-mtime", "--no-playlist",
        ] + jsRuntimeArgs + [
            "-P", folder,
            "-o", Self.escapeTemplateLiteral(prefix) + "%(title)s.%(ext)s",
            "--ffmpeg-location", helpersPath,
            "--newline", "--progress",
            "--progress-template", "download:\(Self.progressMarker)%(progress)j|%(info.format_id)s",
            "--progress-template", "postprocess:\(Self.postprocessMarker)%(progress.postprocessor)s",
            "--print", "after_move:\(Self.fileMarker)%(filepath)s",
        ]
    }

    /// Format arguments from the table in the plan.
    public static func formatArguments(choice: FormatChoice, target: CompatibilityTable.Target) -> [String] {
        var args = ["-f", choice.formatSpec]
        switch target.mode {
        case .merge(let c):
            args += ["--merge-output-format", c.rawValue]
            if target.tagHVC1 { args += ["--ppa", "Merger+ffmpeg_o:-tag:v hvc1"] }
        case .remux(let c):
            args += ["--remux-video", c.rawValue]
            if target.tagHVC1 { args += ["--ppa", "VideoRemuxer+ffmpeg_o:-tag:v hvc1"] }
        case .keep:
            break
        }
        return args
    }

    /// `%` in a literal part of an output template must be doubled.
    public static func escapeTemplateLiteral(_ s: String) -> String {
        s.replacingOccurrences(of: "%", with: "%%")
    }

    /// `--version`
    public static let versionArguments = ["--version"]
}
