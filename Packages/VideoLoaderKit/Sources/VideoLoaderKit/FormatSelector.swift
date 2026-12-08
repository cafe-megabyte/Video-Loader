import Foundation

/// Chooses the suggested formats (Plan.md, "Selection rules").
///
/// Video, best first:
///   0. no sign-language version (DGS) and no audio-description version
///   1. most pixels (width × height), 2. highest fps,
///   3. codec rank H.264 > HEVC > AV1 > other compatible > VP9 > VP8,
///   4. codec named rather than guessed from the extension,
///   5. highest bitrate (vbr, else tbr) – only compared within one codec because of 3.
/// Audio:
///   1. audio description last, 2. language tier from the setting (with "Original"), then all other real
///   tracks, then automatic dubs, 3. within the tier the AAC rule (≥ 75 %), 4. non-DRC before DRC.
/// Mode "best MP4" ("Bestes MP4" in the UI): the same rules, but only H.264 pictures (combined ones only with AAC)
/// and, within the language tier, AAC before everything else. No H.264 at all → best picture as usual; no AAC in
/// the tier → the tier's best track. The language always beats the codec.
public struct FormatSelector: Sendable {
    public var languageOrder: [AudioLanguage]

    public init(languageOrder: [AudioLanguage] = AudioLanguage.defaultOrder) {
        self.languageOrder = languageOrder
    }

    // MARK: - Suggestion

    public struct Suggestion: Sendable, Hashable {
        public var choice: FormatChoice
        /// Only one sensible combination – no sheet needed.
        public var autoStart: Bool
    }

    public func suggest(_ formats: [Format], mode: SelectionMode = .bestQuality) -> Suggestion? {
        let videos = formats.filter { $0.kind == .video }
        let audios = formats.filter { $0.kind == .audio }
        let combined = formats.filter { $0.kind == .combined }

        let autoStart = (combined.count == 1 && videos.isEmpty && audios.isEmpty)
            || (combined.isEmpty && videos.count == 1 && audios.count == 1)
            || (formats.count == 1)

        // Candidates for the picture: video-only formats need an audio track to pair with; without audio-only
        // formats only combined ones count (unless there are none).
        var pictureCandidates = combined
        if !audios.isEmpty || combined.isEmpty { pictureCandidates += videos }
        if mode == .bestMP4 {
            let mp4 = pictureCandidates.filter { Self.isH264($0) && ($0.kind != .combined || Self.isAAC($0)) }
            if !mp4.isEmpty { pictureCandidates = mp4 }
        }

        if let best = bestVideo(pictureCandidates) {
            if best.kind == .combined {
                return Suggestion(choice: .combined(best.id), autoStart: autoStart)
            }
            let audio = bestAudio(audios, video: best, mode: mode)
            return Suggestion(choice: FormatChoice(videoID: best.id, audioID: audio?.id), autoStart: autoStart)
        }
        if let audio = bestAudio(audios, video: nil, mode: mode) {
            return Suggestion(choice: FormatChoice(videoID: nil, audioID: audio.id), autoStart: autoStart)
        }
        return nil
    }

    // MARK: - Video

    public func bestVideo(_ candidates: [Format]) -> Format? {
        rankedVideos(candidates).first
    }

    /// Best first.
    public func rankedVideos(_ candidates: [Format]) -> [Format] {
        let indexed = candidates.enumerated().map { ($0.offset, $0.element) }
        return indexed.sorted { a, b in
            let c = compareVideo(a.1, b.1)
            if c != 0 { return c > 0 }
            return a.0 > b.0 // yt-dlp lists worst first: the later one wins a full tie
        }.map(\.1)
    }

    /// > 0: a is better.
    func compareVideo(_ a: Format, _ b: Format) -> Int {
        let ka = videoKey(a), kb = videoKey(b)
        for (x, y) in zip(ka, kb) where x != y { return x > y ? 1 : -1 }
        return 0
    }

    func videoKey(_ f: Format) -> [Double] {
        let codec = CompatibilityTable.videoCodec(f.vcodec, ext: f.ext)
        let special = f.isSignLanguage || (f.kind == .combined && f.isDescriptive)
        return [
            special ? 0 : 1,
            Double(f.pixels),
            f.fps ?? 0,
            Double(CompatibilityTable.rank(codec.codec)),
            codec.known ? 1 : 0,
            f.vbr ?? f.tbr ?? 0,
        ]
    }

    // MARK: - Reason for the suggestion

    /// Why the suggested picture is ahead of the best other format of the same resolution: the first rule that
    /// sets them apart, e.g. "Bildrate bekannt (30 fps)". nil when no other format has that resolution or none of
    /// the rules decides. Shown under the suggestion as "★ Bei gleicher Auflösung entscheidet: …".
    public static func videoReason(_ best: Format, among formats: [Format], mode: SelectionMode = .bestQuality) -> String? {
        guard best.kind != .audio, best.height != nil else { return nil }
        let selector = FormatSelector()
        let rivals = formats.filter { $0.kind != .audio && $0.id != best.id && $0.height != nil && $0.pixels == best.pixels }
        guard let rival = selector.rankedVideos(rivals).first else { return nil }
        let a = selector.videoKey(best), b = selector.videoKey(rival)
        guard let i = a.indices.first(where: { a[$0] != b[$0] }) else { return nil }
        // Ahead only because of the mode ("Bestes MP4" takes H.264 even when another picture ranks higher).
        if a[i] < b[i] { return mode == .bestMP4 && isH264(best) ? "H.264 für MP4" : nil }
        func fps(_ v: Double) -> String { "\(Int(v.rounded()))" }
        switch i {
        case 0: return "ohne Gebärdensprache oder Audiodeskription"
        case 2:
            guard let mine = best.fps else { return nil }
            return rival.fps.map { "höhere Bildrate (\(fps(mine)) statt \(fps($0)) fps)" } ?? "Bildrate bekannt (\(fps(mine)) fps)"
        case 3: return "Codec \(CompatibilityTable.videoName(best)) statt \(CompatibilityTable.videoName(rival))"
        case 4: return "Codec bekannt (\(CompatibilityTable.videoName(best)))"
        case 5:
            guard let mine = best.vbr ?? best.tbr, let other = rival.vbr ?? rival.tbr else { return "höhere Datenrate" }
            return "höhere Datenrate (\(FormatText.bitrateText(best, mine)) statt \(FormatText.bitrateText(rival, other)))"
        default: return nil
        }
    }

    // MARK: - Audio

    /// `video` nil: audio only.
    public func bestAudio(_ candidates: [Format], video: Format?, mode: SelectionMode = .bestQuality) -> Format? {
        rankedAudios(candidates, video: video, mode: mode).first
    }

    /// Best first. The first entry follows all rules; the rest are ordered by tier, then by rule 3 per tier.
    public func rankedAudios(_ candidates: [Format], video: Format?, mode: SelectionMode = .bestQuality) -> [Format] {
        guard !candidates.isEmpty else { return [] }
        let original = originalLanguage(candidates)
        let preferCompatible = video == nil || CompatibilityTable.isVideoCompatible(video!)
        let byTier = Dictionary(grouping: candidates.enumerated().map { ($0.offset, $0.element) }) {
            tier($0.1, originalLanguage: original)
        }
        var result: [Format] = []
        for t in byTier.keys.sorted() {
            let ranked = rankWithinTier(byTier[t]!, preferCompatible: preferCompatible)
            if mode == .bestMP4 {
                result += ranked.filter(Self.isAAC) + ranked.filter { !Self.isAAC($0) }
            } else {
                result += ranked
            }
        }
        return result
    }

    /// Lower is better.
    func tier(_ f: Format, originalLanguage: String?) -> Int {
        let n = languageOrder.count
        if f.isDescriptive { return n + 3 }
        if f.isAutoDub { return n + 1 }
        for (i, entry) in languageOrder.enumerated() {
            switch entry {
            case .original:
                if f.isOriginal { return i }
                if let o = originalLanguage, let l = f.language, l.lowercased() == o { return i }
            case .language(let code):
                if Self.primaryLanguage(f.language) == code.lowercased() { return i }
            }
        }
        return n
    }

    /// The original language: a track named "original", else the language with the highest
    /// language_preference – only if exactly one language has that value.
    func originalLanguage(_ formats: [Format]) -> String? {
        if let named = formats.first(where: { $0.isOriginal && $0.language != nil }) {
            return named.language!.lowercased()
        }
        var best: [String: Int] = [:]
        for f in formats {
            guard let l = f.language?.lowercased(), let p = f.languagePreference else { continue }
            best[l] = max(best[l] ?? Int.min, p)
        }
        guard let top = best.values.max() else { return nil }
        let winners = best.filter { $0.value == top }
        return winners.count == 1 ? winners.first!.key : nil
    }

    private func rankWithinTier(_ items: [(Int, Format)], preferCompatible: Bool) -> [Format] {
        func bitrate(_ f: Format) -> Double { f.abr ?? f.tbr ?? 0 }
        func better(_ a: (Int, Format), _ b: (Int, Format)) -> Bool {
            let ba = bitrate(a.1), bb = bitrate(b.1)
            if ba != bb { return ba > bb }
            if a.1.isDRC != b.1.isDRC { return !a.1.isDRC }
            let ka = CompatibilityTable.audioCodec(a.1.acodec, ext: a.1.ext).known
            let kb = CompatibilityTable.audioCodec(b.1.acodec, ext: b.1.ext).known
            if ka != kb { return ka }
            return a.0 > b.0
        }
        let compatible = items.filter { CompatibilityTable.isAudioCompatible($0.1) }.sorted(by: better)
        let other = items.filter { !CompatibilityTable.isAudioCompatible($0.1) }.sorted(by: better)
        guard preferCompatible, let c = compatible.first else {
            return items.sorted(by: better).map(\.1)
        }
        guard let o = other.first else { return compatible.map(\.1) }
        if bitrate(c.1) >= CompatibilityTable.compatibleAudioThreshold * bitrate(o.1) {
            return (compatible + other).map(\.1)
        }
        return items.sorted(by: better).map(\.1)
    }

    public static func isH264(_ f: Format) -> Bool { CompatibilityTable.videoCodec(f.vcodec, ext: f.ext).codec == .h264 }
    public static func isAAC(_ f: Format) -> Bool { CompatibilityTable.audioCodec(f.acodec, ext: f.ext).codec == .aac }

    /// For "Bestes MP4": why a choice is not H.264 + AAC (nil when it is, or when there is nothing to say).
    public static func mp4Shortfall(_ choice: FormatChoice?, in formats: [Format]) -> String? {
        guard let choice else { return nil }
        let video = formats.first { $0.id == choice.videoID }
        let audio = video?.kind == .combined ? video : formats.first { $0.id == choice.audioID }
        let noVideo = video.map { !isH264($0) } ?? false
        let noAudio = audio.map { !isAAC($0) } ?? false
        switch (noVideo, noAudio) {
        case (true, true): return "Dieses Video gibt es nicht als H.264 mit AAC – vorgeschlagen ist die beste Alternative."
        case (true, false): return "Dieses Video gibt es nicht als H.264 – vorgeschlagen ist das beste andere Bild."
        case (false, true): return "In dieser Sprache gibt es kein AAC – vorgeschlagen ist die beste andere Tonspur."
        case (false, false): return nil
        }
    }

    // MARK: - Languages

    /// "de", "de-DE", "de_AT", "deu", "ger" → "de".
    public static func primaryLanguage(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        let base = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? code.lowercased()
        return iso639_2[base] ?? base
    }

    static let iso639_2: [String: String] = [
        "deu": "de", "ger": "de", "eng": "en", "fra": "fr", "fre": "fr", "spa": "es", "ita": "it", "nld": "nl", "dut": "nl",
        "por": "pt", "rus": "ru", "jpn": "ja", "zho": "zh", "chi": "zh", "kor": "ko", "pol": "pl", "tur": "tr", "ara": "ar",
        "hin": "hi", "swe": "sv", "dan": "da", "nor": "no", "nob": "nb", "fin": "fi", "ces": "cs", "cze": "cs", "ell": "el",
        "gre": "el", "hun": "hu", "ukr": "uk", "ron": "ro", "rum": "ro", "heb": "he", "ind": "id", "vie": "vi", "tha": "th",
    ]

    /// Re-check a stored choice against a new analysis (retry, other yt-dlp version): keeps it when all
    /// IDs still exist, otherwise chooses anew.
    public func revalidate(_ choice: FormatChoice?, against formats: [Format],
                           mode: SelectionMode = .bestQuality) -> FormatChoice? {
        if let choice, choice.isValid {
            let ids = Set(formats.map(\.id))
            let ok = [choice.videoID, choice.audioID].compactMap { $0 }.allSatisfy { ids.contains($0) }
            if ok { return choice }
        }
        return suggest(formats, mode: mode)?.choice
    }
}
