import Foundation

// MARK: - Jobs

/// State of a job in the list (Plan.md, "Job rows").
public enum JobState: String, Codable, Sendable, CaseIterable {
    /// Waiting for a free download slot (FIFO).
    case waiting
    /// Playlist job: runs its own `-J` before downloading (already occupies a slot).
    case analyzing
    case downloading
    case finished
    case failed
    case cancelled

    public var isActive: Bool { self == .waiting || self == .analyzing || self == .downloading }
    public var isDone: Bool { !isActive }
    /// Finished, failed and cancelled entries may be cleared from the list and retried (failed/cancelled).
    public var canRetry: Bool { self == .failed || self == .cancelled }
}

/// Phase while a job is in `.downloading`.
public enum Phase: String, Codable, Sendable {
    case video
    case audio
    case merging
    case postprocessing
}

/// Where a job came from: the name of a Mac or of an iPhone (from the iOS settings).
public struct Origin: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case mac, device }
    public var kind: Kind
    public var name: String

    public init(kind: Kind, name: String) {
        self.kind = kind
        self.name = name
    }
}

/// The formats chosen for a download. Exactly one of the cases below:
/// - video + audio (`videoID` and `audioID`)
/// - combined format (`videoID` is a combined format, `audioID` nil)
/// - video only (`videoID`, `audioID` nil, `isCombined` false)
/// - audio only (`audioID`, `videoID` nil)
public struct FormatChoice: Codable, Sendable, Hashable {
    public var videoID: String?
    public var audioID: String?
    /// true when `videoID` names a combined (video + audio) format.
    public var isCombined: Bool

    public init(videoID: String?, audioID: String?, isCombined: Bool = false) {
        self.videoID = videoID
        self.audioID = isCombined ? nil : audioID
        self.isCombined = isCombined && videoID != nil
    }

    public static func combined(_ id: String) -> FormatChoice { FormatChoice(videoID: id, audioID: nil, isCombined: true) }

    public var isValid: Bool { videoID != nil || audioID != nil }

    /// The `-f` expression for yt-dlp.
    public var formatSpec: String {
        switch (videoID, audioID) {
        case let (v?, a?): return "\(v)+\(a)"
        case let (v?, nil): return v
        case let (nil, a?): return a
        case (nil, nil): return ""
        }
    }
}

/// Position of a job inside a playlist download (Plan.md, "Playlists").
public struct PlaylistPosition: Codable, Sendable, Hashable {
    /// 1-based position from `--flat-playlist`.
    public var index: Int
    public var count: Int
    public var playlistURL: String

    public init(index: Int, count: Int, playlistURL: String) {
        self.index = index
        self.count = count
        self.playlistURL = playlistURL
    }

    /// `001 - `, with at least 3 digits and as many as `count` needs.
    public var filePrefix: String {
        let digits = max(3, String(count).count)
        let n = String(index)
        return String(repeating: "0", count: max(0, digits - n.count)) + n + " - "
    }
}

public struct Job: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var url: String
    public var title: String?
    public var origin: Origin
    public var createdAt: Date
    public var state: JobState
    public var phase: Phase?
    /// 0…1 of the current part.
    public var progress: Double?
    /// Bytes per second.
    public var speed: Double?
    /// Seconds.
    public var eta: Int?
    public var errorMessage: String?
    /// Job folder relative to the download base folder.
    public var folder: String
    /// Final file relative to the download base folder (from `YTF…`).
    public var file: String?
    /// nil: choose automatically (playlist jobs) – set once chosen.
    public var choice: FormatChoice?
    /// The chosen formats (one or two) – enough to build the command line without a new analysis.
    public var formats: [Format]?
    public var useAlternativeVersion: Bool
    public var playlist: PlaylistPosition?
    /// Rule for choosing automatically (playlist videos, retries); nil = best quality (older jobs).
    public var mode: SelectionMode?
    /// yt-dlp version that ran (or runs) the job.
    public var ytdlpVersion: String?
    /// Process group of the running yt-dlp (Mac master only, for crash recovery).
    public var pgid: Int32?

    public init(id: UUID = UUID(), url: String, title: String? = nil, origin: Origin, createdAt: Date = Date(),
                state: JobState = .waiting, folder: String, choice: FormatChoice?, formats: [Format]? = nil,
                useAlternativeVersion: Bool = false, playlist: PlaylistPosition? = nil, mode: SelectionMode? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.origin = origin
        self.createdAt = createdAt
        self.state = state
        self.folder = folder
        self.choice = choice
        self.formats = formats
        self.useAlternativeVersion = useAlternativeVersion
        self.playlist = playlist
        self.mode = mode
    }
}

// MARK: - Formats and probe results

/// What the suggestion optimises for (toggle in the format sheet).
public enum SelectionMode: String, Codable, Sendable, CaseIterable, Hashable {
    /// Best picture and sound, container follows from the codecs (MP4 or MKV).
    case bestQuality
    /// Best H.264 video and AAC audio – always MP4. Falls back per track when a video has none.
    case bestMP4

    /// UserDefaults key of the last mode used in the format sheet.
    public static let defaultsKey = "selectionMode"

    public static func stored(in defaults: UserDefaults) -> SelectionMode {
        defaults.string(forKey: defaultsKey).flatMap(SelectionMode.init(rawValue:)) ?? .bestQuality
    }
}


public enum FormatKind: String, Codable, Sendable {
    case video, audio, combined
}

/// A format as reduced by `FormatParser` from yt-dlp's `-J` output.
public struct Format: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var ext: String
    public var kind: FormatKind
    /// Codec strings as yt-dlp reports them; nil = unknown.
    public var vcodec: String?
    public var acodec: String?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var vbr: Double?
    public var abr: Double?
    public var tbr: Double?
    public var language: String?
    public var languagePreference: Int?
    public var note: String?
    public var proto: String?
    public var dynamicRange: String?
    /// filesize, else filesize_approx, else bitrate × duration (FormatParser).
    public var filesize: Int64?
    /// true: `filesize` is an estimate (filesize_approx or bitrate × duration). nil from older masters.
    public var sizeEstimated: Bool?
    public var isDRC: Bool
    public var isDescriptive: Bool
    public var isAutoDub: Bool
    public var isSignLanguage: Bool
    public var isOriginal: Bool

    public init(id: String, ext: String, kind: FormatKind, vcodec: String? = nil, acodec: String? = nil,
                width: Int? = nil, height: Int? = nil, fps: Double? = nil, vbr: Double? = nil, abr: Double? = nil,
                tbr: Double? = nil, language: String? = nil, languagePreference: Int? = nil, note: String? = nil,
                proto: String? = nil, dynamicRange: String? = nil, filesize: Int64? = nil, sizeEstimated: Bool? = nil, isDRC: Bool = false,
                isDescriptive: Bool = false, isAutoDub: Bool = false, isSignLanguage: Bool = false, isOriginal: Bool = false) {
        self.id = id
        self.ext = ext
        self.kind = kind
        self.vcodec = vcodec
        self.acodec = acodec
        self.width = width
        self.height = height
        self.fps = fps
        self.vbr = vbr
        self.abr = abr
        self.tbr = tbr
        self.language = language
        self.languagePreference = languagePreference
        self.note = note
        self.proto = proto
        self.dynamicRange = dynamicRange
        self.filesize = filesize
        self.sizeEstimated = sizeEstimated
        self.isDRC = isDRC
        self.isDescriptive = isDescriptive
        self.isAutoDub = isAutoDub
        self.isSignLanguage = isSignLanguage
        self.isOriginal = isOriginal
    }

    /// The bitrate is the site's nominal figure, not one of the stream: yt-dlp knows no codec (for YouPorn's MP4
    /// files it takes "4000k" from the file name).
    public var bitrateEstimated: Bool { kind == .audio ? acodec == nil : vcodec == nil }

    public var hasVideo: Bool { kind != .audio }
    public var hasAudio: Bool { kind != .video }
    /// Pixel count (width × height); without width, 16:9 is assumed.
    public var pixels: Int {
        guard let h = height else { return 0 }
        return (width ?? (h * 16 / 9)) * h
    }
}

public struct PlaylistEntry: Codable, Sendable, Hashable {
    public var id: String
    public var url: String
    public var title: String?

    public init(id: String, url: String, title: String?) {
        self.id = id
        self.url = url
        self.title = title
    }
}

public struct PlaylistSummary: Codable, Sendable, Hashable {
    public var id: String?
    public var title: String?
    public var url: String
    public var count: Int
    public var entries: [PlaylistEntry]

    public init(id: String?, title: String?, url: String, count: Int, entries: [PlaylistEntry]) {
        self.id = id
        self.title = title
        self.url = url
        self.count = count
        self.entries = entries
    }
}

/// Reduced result of an analysis (`-J`), small enough for the relay and iOS.
public struct ProbeResult: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// A single video.
        case video
        /// A pure playlist URL.
        case playlist
        /// `watch?v=…&list=…`: a video that belongs to a playlist.
        case videoInPlaylist
    }

    public var kind: Kind
    public var url: String
    public var title: String?
    public var duration: Double?
    public var thumbnailURL: String?
    public var formats: [Format]
    /// The master's suggestion (nil for a pure playlist): best quality.
    public var suggestion: FormatChoice?
    /// The master's suggestion for "Bestes MP4" (H.264 + AAC). nil from older masters.
    public var mp4Suggestion: FormatChoice?
    /// Format IDs best first, for clients without FormatSelector (web app). nil from older masters.
    public var videoOrder: [String]?
    public var audioOrder: [String]?
    public var mp4AudioOrder: [String]?
    /// Why the suggested picture wins among formats of the same resolution, per mode, as shown under the
    /// suggestion ("★ Bei gleicher Auflösung entscheidet: …"). nil when nothing of that resolution competes, or from
    /// older masters.
    public var suggestionReason: String?
    public var mp4SuggestionReason: String?
    /// Direct media URL per format ID ("URL kopieren" in the sheets). nil from older masters.
    public var formatURLs: [String: String]?
    /// true: only one sensible combination – start without a sheet.
    public var autoStart: Bool
    public var playlist: PlaylistSummary?
    public var useAlternativeVersion: Bool
    public var ytdlpVersion: String?

    public init(kind: Kind, url: String, title: String?, duration: Double?, thumbnailURL: String?, formats: [Format],
                suggestion: FormatChoice?, mp4Suggestion: FormatChoice? = nil, videoOrder: [String]? = nil,
                audioOrder: [String]? = nil, mp4AudioOrder: [String]? = nil, suggestionReason: String? = nil,
                mp4SuggestionReason: String? = nil, formatURLs: [String: String]? = nil,
                autoStart: Bool, playlist: PlaylistSummary?, useAlternativeVersion: Bool = false, ytdlpVersion: String? = nil) {
        self.kind = kind
        self.url = url
        self.title = title
        self.duration = duration
        self.thumbnailURL = thumbnailURL
        self.formats = formats
        self.suggestion = suggestion
        self.mp4Suggestion = mp4Suggestion
        self.videoOrder = videoOrder
        self.audioOrder = audioOrder
        self.mp4AudioOrder = mp4AudioOrder
        self.suggestionReason = suggestionReason
        self.mp4SuggestionReason = mp4SuggestionReason
        self.formatURLs = formatURLs
        self.autoStart = autoStart
        self.playlist = playlist
        self.useAlternativeVersion = useAlternativeVersion
        self.ytdlpVersion = ytdlpVersion
    }

    /// The suggestion for a mode (older masters only send best quality).
    public func suggestion(for mode: SelectionMode) -> FormatChoice? {
        mode == .bestMP4 ? (mp4Suggestion ?? suggestion) : suggestion
    }

    /// The reason line for a mode's suggestion (see `suggestionReason`).
    public func suggestionReason(for mode: SelectionMode) -> String? {
        mode == .bestMP4 ? (mp4SuggestionReason ?? (mp4Suggestion == nil ? suggestionReason : nil)) : suggestionReason
    }

    /// "★ Bei gleicher Auflösung entscheidet: Bildrate bekannt (30 fps)" for the picture `videoID`, nil when no other
    /// format of its resolution competes.
    public static func reasonLine(videoID: String?, formats: [Format], mode: SelectionMode) -> String? {
        guard let id = videoID, let f = formats.first(where: { $0.id == id }),
              let reason = FormatSelector.videoReason(f, among: formats, mode: mode) else { return nil }
        return "★ Bei gleicher Auflösung entscheidet: " + reason
    }

    /// The direct URL of a format, if the master sent one.
    public func directURL(_ id: String?) -> String? {
        guard let id else { return nil }
        return formatURLs?[id]
    }

    public func format(_ id: String?) -> Format? {
        guard let id else { return nil }
        return formats.first { $0.id == id }
    }
}

// MARK: - Audio language order

/// One entry of the setting "Sprachreihenfolge Audio": a language or the placeholder "Original".
public enum AudioLanguage: Codable, Sendable, Hashable, Identifiable {
    case original
    /// ISO 639-1 code, e.g. "de".
    case language(String)

    public var id: String {
        switch self {
        case .original: return "original"
        case .language(let c): return c
        }
    }

    /// Default: German, Original, English.
    public static let defaultOrder: [AudioLanguage] = [.language("de"), .original, .language("en")]

    public var displayName: String {
        switch self {
        case .original: return "Original"
        case .language(let c): return Locale(identifier: "de").localizedString(forLanguageCode: c) ?? c
        }
    }
}
