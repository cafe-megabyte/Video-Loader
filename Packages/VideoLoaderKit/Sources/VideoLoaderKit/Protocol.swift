import Foundation

/// Wire protocol shared by LAN (Mac ↔ Mac) and relay (Mac ↔ PHP ↔ iPhone).
/// Every message carries `v`; on a mismatch the apps say "Bitte alle Apps aktualisieren" instead of failing silently.
public enum WireProtocol {
    public static let version = 1

    public static let updateMessage = "Bitte alle Apps aktualisieren (Protokollversion passt nicht)."

    public static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }
}

// MARK: - Master state

/// Settings that belong to the master; clients show them read-only.
public struct MasterSettings: Codable, Sendable, Hashable {
    public var baseFolder: String
    /// Share URL of the download folder for clients, e.g. smb://server.local/Downloads.
    public var shareURL: String?
    /// 0 = unlimited.
    public var maxConcurrent: Int
    public var languageOrder: [AudioLanguage]
    public var socketTimeout: Int

    public init(baseFolder: String, shareURL: String?, maxConcurrent: Int, languageOrder: [AudioLanguage], socketTimeout: Int) {
        self.baseFolder = baseFolder
        self.shareURL = shareURL
        self.maxConcurrent = maxConcurrent
        self.languageOrder = languageOrder
        self.socketTimeout = socketTimeout
    }
}

public struct ToolVersions: Codable, Sendable, Hashable {
    /// nil: yt-dlp not loaded yet – analysis and download are blocked.
    public var ytdlp: String?
    /// Pinned alternative release; nil = not set up.
    public var alternative: String?
    public var ffmpeg: String?
    public var quickjs: String?

    public init(ytdlp: String? = nil, alternative: String? = nil, ffmpeg: String? = nil, quickjs: String? = nil) {
        self.ytdlp = ytdlp
        self.alternative = alternative
        self.ffmpeg = ffmpeg
        self.quickjs = quickjs
    }
}

/// Always a complete list with a running version number (no deltas).
public struct Snapshot: Codable, Sendable, Hashable {
    public var v: Int
    /// Increases with every change.
    public var version: Int
    public var masterID: String
    public var masterName: String
    public var jobs: [Job]
    public var settings: MasterSettings
    public var tools: ToolVersions
    public var generatedAt: Date

    public init(version: Int, masterID: String, masterName: String, jobs: [Job], settings: MasterSettings, tools: ToolVersions,
                generatedAt: Date = Date()) {
        self.v = WireProtocol.version
        self.version = version
        self.masterID = masterID
        self.masterName = masterName
        self.jobs = jobs
        self.settings = settings
        self.tools = tools
        self.generatedAt = generatedAt
    }

    public var hasAlternativeVersion: Bool { tools.alternative != nil }
}

// MARK: - Commands

/// What a client (LAN client or iPhone via relay) asks the master to do.
public struct Command: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case probe, start, cancel, retry, clear
    }

    public var v: Int
    public var kind: Kind
    /// probe/start
    public var url: String?
    /// probe/start/retry: use the alternative yt-dlp version.
    public var alt: Bool?
    /// cancel/retry
    public var jobID: UUID?
    /// start
    public var start: StartRequest?
    /// retry: a new choice (after the sheet, when the other yt-dlp version lacks the stored formats).
    public var choice: FormatChoice?
    public var formats: [Format]?

    public init(kind: Kind, url: String? = nil, alt: Bool? = nil, jobID: UUID? = nil, start: StartRequest? = nil,
                choice: FormatChoice? = nil, formats: [Format]? = nil) {
        self.v = WireProtocol.version
        self.kind = kind
        self.url = url
        self.alt = alt
        self.jobID = jobID
        self.start = start
        self.choice = choice
        self.formats = formats
    }

    public static func probe(_ url: String, alt: Bool) -> Command { Command(kind: .probe, url: url, alt: alt) }
    public static func cancel(_ id: UUID) -> Command { Command(kind: .cancel, jobID: id) }
    public static func retry(_ id: UUID, alt: Bool, choice: FormatChoice? = nil, formats: [Format]? = nil) -> Command {
        Command(kind: .retry, alt: alt, jobID: id, choice: choice, formats: formats)
    }
    public static let clear = Command(kind: .clear)
    public static func start(_ r: StartRequest) -> Command { Command(kind: .start, url: r.url, alt: r.useAlternativeVersion, start: r) }
}

/// Start a download after the sheet (or directly when there is only one sensible combination).
public struct StartRequest: Codable, Sendable, Hashable {
    public var url: String
    public var title: String?
    /// nil for a whole playlist (every video chooses automatically).
    public var choice: FormatChoice?
    /// The chosen formats (one or two), so that the master need not analyse again.
    public var formats: [Format]
    /// true: one job per video of `playlist`.
    public var wholePlaylist: Bool
    public var playlist: PlaylistSummary?
    public var useAlternativeVersion: Bool
    public var origin: Origin
    /// Rule for videos that choose automatically (whole playlist, later retries); nil = best quality.
    public var mode: SelectionMode?

    public init(url: String, title: String?, choice: FormatChoice?, formats: [Format], wholePlaylist: Bool,
                playlist: PlaylistSummary?, useAlternativeVersion: Bool, origin: Origin, mode: SelectionMode? = nil) {
        self.url = url
        self.title = title
        self.choice = choice
        self.formats = formats
        self.wholePlaylist = wholePlaylist
        self.playlist = playlist
        self.useAlternativeVersion = useAlternativeVersion
        self.origin = origin
        self.mode = mode
    }

    /// Builds the request from a probe result and a choice in the sheet.
    public static func from(probe: ProbeResult, choice: FormatChoice?, wholePlaylist: Bool, origin: Origin,
                            mode: SelectionMode = .bestQuality) -> StartRequest {
        let ids = [choice?.videoID, choice?.audioID].compactMap { $0 }
        let formats = probe.formats.filter { ids.contains($0.id) }
        let url = wholePlaylist ? (probe.playlist?.url ?? probe.url) : probe.url
        return StartRequest(url: url, title: wholePlaylist ? probe.playlist?.title : probe.title,
                            choice: wholePlaylist ? nil : choice, formats: wholePlaylist ? [] : formats,
                            wholePlaylist: wholePlaylist, playlist: wholePlaylist ? probe.playlist : nil,
                            useAlternativeVersion: probe.useAlternativeVersion, origin: origin, mode: mode)
    }
}

/// Answer to a command.
public struct CommandResult: Codable, Sendable, Hashable {
    public var v: Int
    public var ok: Bool
    public var probe: ProbeResult?
    public var error: String?

    public init(ok: Bool, probe: ProbeResult? = nil, error: String? = nil) {
        self.v = WireProtocol.version
        self.ok = ok
        self.probe = probe
        self.error = error
    }

    public static let success = CommandResult(ok: true)
    public static func failure(_ message: String) -> CommandResult { CommandResult(ok: false, error: message) }
}

/// A job finished or failed – for notifications on all apps.
public struct JobEvent: Codable, Sendable, Hashable {
    public var v: Int
    public var jobID: UUID
    public var title: String
    public var state: JobState
    public var message: String?
    public var origin: Origin

    public init(jobID: UUID, title: String, state: JobState, message: String?, origin: Origin) {
        self.v = WireProtocol.version
        self.jobID = jobID
        self.title = title
        self.state = state
        self.message = message
        self.origin = origin
    }

    public var notificationTitle: String {
        state == .finished ? "Download fertig" : "Download fehlgeschlagen"
    }

    public var notificationBody: String {
        if let message, state != .finished { return "\(title)\n\(message)" }
        return title
    }
}
