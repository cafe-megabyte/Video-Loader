import Foundation

/// Turns yt-dlp's `-J` output into the reduced model (Plan.md, "Analysis").
public enum FormatParser {
    public struct VideoInfo: Sendable, Hashable {
        public var id: String?
        public var title: String?
        public var duration: Double?
        public var thumbnailURL: String?
        public var webpageURL: String?
        public var formats: [Format]
        /// Direct media URL per format ID (http/https only; HLS: the playlist URL). Not part of `Format`, so
        /// jobs and snapshots stay small.
        public var formatURLs: [String: String] = [:]
    }

    public enum Info: Sendable, Hashable {
        case video(VideoInfo)
        case playlist(PlaylistSummary)
    }

    public enum ParseError: Error, LocalizedError, Equatable {
        case notJSON
        case noFormats

        public var errorDescription: String? {
            switch self {
            case .notJSON: return "yt-dlp lieferte keine lesbare Antwort."
            case .noFormats: return "yt-dlp fand keine ladbaren Formate."
            }
        }
    }

    public static func parse(_ data: Data, requestURL: String? = nil) throws -> Info {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ParseError.notJSON }
        if (obj["_type"] as? String) == "playlist" || (obj["entries"] != nil && obj["formats"] == nil) {
            return .playlist(parsePlaylist(obj, requestURL: requestURL))
        }
        return .video(try parseVideo(obj))
    }

    public static func parseVideo(_ data: Data) throws -> VideoInfo {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ParseError.notJSON }
        return try parseVideo(obj)
    }

    // MARK: - Video

    static func parseVideo(_ obj: [String: Any]) throws -> VideoInfo {
        var raw = (obj["formats"] as? [[String: Any]]) ?? []
        if raw.isEmpty, obj["format_id"] != nil {
            raw = [obj] // single-format result without a formats list
        }
        var formats = raw.compactMap(format(from:))
        guard !formats.isEmpty else { throw ParseError.noFormats }
        markAutoDubs(&formats)
        estimateSizes(&formats, duration: double(obj["duration"]))
        let kept = Set(formats.map(\.id))
        var urls: [String: String] = [:]
        for f in raw {
            guard let id = string(f["format_id"]), kept.contains(id), let u = directURL(f["url"]) else { continue }
            urls[id] = u
        }
        return VideoInfo(
            id: obj["id"] as? String,
            title: obj["title"] as? String,
            duration: double(obj["duration"]),
            thumbnailURL: obj["thumbnail"] as? String,
            webpageURL: obj["webpage_url"] as? String,
            formats: formats,
            formatURLs: urls
        )
    }

    static func format(from f: [String: Any]) -> Format? {
        guard let id = string(f["format_id"]) else { return nil }
        let ext = (f["ext"] as? String ?? "").lowercased()
        let note = f["format_note"] as? String
        let lowNote = (note ?? "").lowercased()
        // Storyboards and other image formats are no media.
        if ext == "mhtml" || lowNote.contains("storyboard") { return nil }
        let vcodec = f["vcodec"] as? String
        let acodec = f["acodec"] as? String
        let kind: FormatKind
        switch (vcodec?.lowercased() == "none", acodec?.lowercased() == "none") {
        case (true, true): return nil
        case (true, false): kind = .audio
        case (false, true): kind = .video
        case (false, false): kind = .combined
        }
        let language = (f["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let lowID = id.lowercased()
        let fps = double(f["fps"])
        return Format(
            id: id,
            ext: ext,
            kind: kind,
            vcodec: vcodec?.lowercased() == "none" ? nil : vcodec,
            acodec: acodec?.lowercased() == "none" ? nil : acodec,
            width: int(f["width"]),
            height: int(f["height"]),
            fps: (fps ?? 0) > 0 ? fps : nil,
            vbr: positive(double(f["vbr"])),
            abr: positive(double(f["abr"])),
            tbr: positive(double(f["tbr"])),
            language: language,
            languagePreference: int(f["language_preference"]),
            note: note,
            proto: f["protocol"] as? String,
            dynamicRange: f["dynamic_range"] as? String,
            filesize: int64(f["filesize"]) ?? int64(f["filesize_approx"]),
            sizeEstimated: int64(f["filesize"]) == nil && int64(f["filesize_approx"]) != nil ? true : nil,
            isDRC: lowID.hasSuffix("-drc") || (note ?? "").contains("DRC"),
            isDescriptive: lowNote.contains("descriptive") || lowNote.contains("audiodeskription")
                || lowNote.contains("audio description") || (language?.lowercased().hasSuffix("-desc") ?? false),
            isAutoDub: lowNote.contains("dubbed-auto") || lowID.contains("dubbed-auto"),
            isSignLanguage: lowNote.contains("sign language") || lowNote.contains("gebärdensprache") || lowID.contains("-dgs"),
            isOriginal: lowNote.contains("original")
        )
    }

    /// Formats without any size (typically HLS) get bitrate × duration as an estimate, the way yt-dlp computes
    /// filesize_approx for others, so the rows can be compared.
    static func estimateSizes(_ formats: inout [Format], duration: Double?) {
        guard let duration, duration > 0 else { return }
        for i in formats.indices where formats[i].filesize == nil {
            guard let kbps = formats[i].tbr ?? formats[i].vbr ?? formats[i].abr else { continue }
            formats[i].filesize = Int64((kbps * 1000 / 8 * duration).rounded())
            formats[i].sizeEstimated = true
        }
    }

    /// YouTube names automatic dubs only in some entries (the HLS ones: "Deutsch (Deutschland) - dubbed-auto"),
    /// the https entries of the same language just say "German (DE)". So every format in a language that is
    /// named as an automatic dub anywhere counts as one.
    static func markAutoDubs(_ formats: inout [Format]) {
        let autoLanguages = Set(formats.filter { $0.isAutoDub }.compactMap { $0.language?.lowercased() })
        guard !autoLanguages.isEmpty else { return }
        for i in formats.indices where formats[i].hasAudio {
            if let l = formats[i].language?.lowercased(), autoLanguages.contains(l), !formats[i].isOriginal {
                formats[i].isAutoDub = true
            }
        }
    }

    // MARK: - Playlist

    static func parsePlaylist(_ obj: [String: Any], requestURL: String?) -> PlaylistSummary {
        let rawEntries = (obj["entries"] as? [Any]) ?? []
        var entries: [PlaylistEntry] = []
        for case let e as [String: Any] in rawEntries {
            guard let id = string(e["id"]) else { continue }
            let url = (e["url"] as? String) ?? (e["webpage_url"] as? String) ?? fallbackURL(id: id, ieKey: e["ie_key"] as? String)
            guard let url else { continue }
            entries.append(PlaylistEntry(id: id, url: url, title: e["title"] as? String))
        }
        let url = (obj["webpage_url"] as? String) ?? (obj["original_url"] as? String) ?? requestURL ?? ""
        return PlaylistSummary(
            id: obj["id"] as? String,
            title: obj["title"] as? String,
            url: url,
            count: entries.count,
            entries: entries
        )
    }

    static func fallbackURL(id: String, ieKey: String?) -> String? {
        if ieKey == "Youtube" { return "https://www.youtube.com/watch?v=\(id)" }
        return nil
    }

    // MARK: - URL helpers

    /// `watch?v=…&list=…` (a video that belongs to a playlist).
    public static func isVideoInPlaylist(_ url: String) -> Bool {
        guard let c = URLComponents(string: url), let items = c.queryItems else { return false }
        let hasList = items.contains { $0.name == "list" && !($0.value ?? "").isEmpty }
        let hasVideo = items.contains { $0.name == "v" && !($0.value ?? "").isEmpty }
        return hasList && hasVideo
    }

    /// URL contains `list=` (YouTube playlists).
    public static func mentionsPlaylist(_ url: String) -> Bool {
        guard let c = URLComponents(string: url), let items = c.queryItems else { return false }
        return items.contains { $0.name == "list" && !($0.value ?? "").isEmpty }
    }

    // MARK: - JSON helpers

    static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    static func double(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    static func int(_ v: Any?) -> Int? {
        double(v).map { Int($0.rounded()) }
    }

    static func int64(_ v: Any?) -> Int64? {
        double(v).map { Int64($0.rounded()) }
    }

    /// Only absolute http(s) URLs.
    static func directURL(_ v: Any?) -> String? {
        guard let s = v as? String, let scheme = URL(string: s)?.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return nil
        }
        return s
    }

    static func positive(_ v: Double?) -> Double? {
        guard let v, v > 0 else { return nil }
        return v
    }
}
