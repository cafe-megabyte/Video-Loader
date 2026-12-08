import Foundation

/// Central, easily changed table: which codecs QuickTime plays, the codec ranking and the AAC threshold
/// (Plan.md, "Selection rules" and "Container table").
public enum CompatibilityTable {
    /// A compatible audio track wins as long as its bitrate is at least this share of the best incompatible one.
    public static let compatibleAudioThreshold = 0.75

    public enum VideoCodec: String, Sendable, Codable {
        case h264, hevc, av1, prores, vp9, vp8, other
    }

    public enum AudioCodec: String, Sendable, Codable {
        case aac, ac3, eac3, alac, mp3, opus, vorbis, flac, other
    }

    /// QuickTime-compatible video codecs (AV1: all devices have M3+/A17 Pro+).
    public static let compatibleVideo: Set<VideoCodec> = [.h264, .hevc, .av1, .prores]
    /// QuickTime-compatible audio codecs. FLAC and Opus-in-MP4 only after the empirical check.
    public static let compatibleAudio: Set<AudioCodec> = [.aac, .ac3, .eac3, .alac, .mp3]

    /// Codec rank at equal resolution and fps: H.264 > HEVC > AV1 > other compatible (ProRes) > incompatible (VP9 > VP8).
    public static func rank(_ c: VideoCodec) -> Int {
        switch c {
        case .h264: return 6
        case .hevc: return 5
        case .av1: return 4
        case .prores: return 3
        case .vp9: return 2
        case .vp8: return 1
        case .other: return 0
        }
    }

    // MARK: Codec recognition

    /// Result of looking at a codec string: the codec and whether it was named (true) or guessed from the extension.
    public struct Recognized<C: Sendable>: Sendable {
        public var codec: C
        public var known: Bool
    }

    public static func videoCodec(_ s: String?, ext: String) -> Recognized<VideoCodec> {
        if let c = parseVideo(s) { return Recognized(codec: c, known: true) }
        // Unknown codec: derived from the extension.
        switch ext.lowercased() {
        case "mp4", "m4v", "mov", "3gp": return Recognized(codec: .h264, known: false)
        case "webm": return Recognized(codec: .vp9, known: false)
        default: return Recognized(codec: .other, known: false)
        }
    }

    public static func audioCodec(_ s: String?, ext: String) -> Recognized<AudioCodec> {
        if let c = parseAudio(s) { return Recognized(codec: c, known: true) }
        switch ext.lowercased() {
        case "m4a", "mp4", "aac", "m4v", "mov", "3gp": return Recognized(codec: .aac, known: false)
        case "mp3": return Recognized(codec: .mp3, known: false)
        case "webm", "opus": return Recognized(codec: .opus, known: false)
        case "ogg", "oga": return Recognized(codec: .vorbis, known: false)
        case "flac": return Recognized(codec: .flac, known: false)
        default: return Recognized(codec: .other, known: false)
        }
    }

    /// nil for unknown / missing codec names.
    static func parseVideo(_ s: String?) -> VideoCodec? {
        guard let raw = s?.lowercased().trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw != "none" else { return nil }
        let c = raw.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: "-", with: "")
        if c.hasPrefix("avc") || c.hasPrefix("h264") { return .h264 }
        if c.hasPrefix("hvc1") || c.hasPrefix("hev1") || c.hasPrefix("hevc") || c.hasPrefix("h265") { return .hevc }
        if c.hasPrefix("av01") || c.hasPrefix("av1") { return .av1 }
        if c.hasPrefix("vp09") || c.hasPrefix("vp9") { return .vp9 }
        if c.hasPrefix("vp08") || c.hasPrefix("vp8") { return .vp8 }
        if c.hasPrefix("apc") || c.hasPrefix("ap4") || c.hasPrefix("prores") { return .prores }
        return .other
    }

    static func parseAudio(_ s: String?) -> AudioCodec? {
        guard let c = s?.lowercased().trimmingCharacters(in: .whitespaces), !c.isEmpty, c != "none" else { return nil }
        if c == "mp4a.6b" || c == "mp4a.69" || c.hasPrefix("mp3") || c == "mp4a.40.34" { return .mp3 }
        if c.hasPrefix("mp4a") || c.hasPrefix("aac") { return .aac }
        if c.hasPrefix("ec-3") || c.hasPrefix("eac3") || c.hasPrefix("ec3") { return .eac3 }
        if c.hasPrefix("ac-3") || c.hasPrefix("ac3") { return .ac3 }
        if c.hasPrefix("alac") { return .alac }
        if c.hasPrefix("opus") { return .opus }
        if c.hasPrefix("vorbis") { return .vorbis }
        if c.hasPrefix("flac") || c.hasPrefix("fLaC".lowercased()) { return .flac }
        return .other
    }

    // MARK: Compatibility of formats

    public static func isVideoCompatible(_ f: Format) -> Bool {
        compatibleVideo.contains(videoCodec(f.vcodec, ext: f.ext).codec)
    }

    public static func isAudioCompatible(_ f: Format) -> Bool {
        compatibleAudio.contains(audioCodec(f.acodec, ext: f.ext).codec)
    }

    /// Combined formats: both parts must be compatible.
    public static func isCompatible(_ f: Format) -> Bool {
        switch f.kind {
        case .video: return isVideoCompatible(f)
        case .audio: return isAudioCompatible(f)
        case .combined: return isVideoCompatible(f) && isAudioCompatible(f)
        }
    }

    public static func isHEVC(_ f: Format) -> Bool { videoCodec(f.vcodec, ext: f.ext).codec == .hevc }

    // MARK: Target container

    public enum Container: String, Sendable, Codable {
        case mp4, mkv, original
    }

    /// What ends up on disk for a choice (Plan table "Container").
    public struct Target: Sendable, Hashable {
        public enum Mode: Sendable, Hashable {
            /// `-f V+A --merge-output-format <c>`
            case merge(Container)
            /// `--remux-video <c>`
            case remux(Container)
            /// Keep the original container.
            case keep
        }

        public var mode: Mode
        /// File extension of the result.
        public var ext: String
        public var compatible: Bool
        public var audioOnly: Bool
        /// Codec names that make the result incompatible (for the display).
        public var incompatibleCodecs: [String]
        /// HEVC in mp4: tag `hvc1` so that QuickTime plays it.
        public var tagHVC1: Bool
    }

    public static func target(video: Format?, audio: Format?) -> Target? {
        switch (video, audio) {
        case let (v?, a?) where v.kind == .video && a.kind == .audio:
            let vc = isVideoCompatible(v), ac = isAudioCompatible(a)
            let ok = vc && ac
            var bad: [String] = []
            if !vc { bad.append(videoName(v)) }
            if !ac { bad.append(audioName(a)) }
            return Target(mode: .merge(ok ? .mp4 : .mkv), ext: ok ? "mp4" : "mkv", compatible: ok, audioOnly: false,
                          incompatibleCodecs: bad, tagHVC1: ok && isHEVC(v))
        case let (v?, nil) where v.kind == .combined:
            let ok = isCompatible(v)
            var bad: [String] = []
            if !isVideoCompatible(v) { bad.append(videoName(v)) }
            if !isAudioCompatible(v) { bad.append(audioName(v)) }
            let ext = v.ext.lowercased()
            if ok {
                return Target(mode: ext == "mp4" ? .keep : .remux(.mp4), ext: "mp4", compatible: true, audioOnly: false,
                              incompatibleCodecs: [], tagHVC1: isHEVC(v))
            }
            return Target(mode: ext == "mkv" ? .keep : .remux(.mkv), ext: "mkv", compatible: false, audioOnly: false,
                          incompatibleCodecs: bad, tagHVC1: false)
        case let (v?, nil) where v.kind == .video:
            let ok = isVideoCompatible(v)
            let ext = v.ext.lowercased()
            if ok {
                return Target(mode: ext == "mp4" ? .keep : .remux(.mp4), ext: "mp4", compatible: true, audioOnly: false,
                              incompatibleCodecs: [], tagHVC1: isHEVC(v))
            }
            return Target(mode: .keep, ext: ext, compatible: false, audioOnly: false, incompatibleCodecs: [videoName(v)], tagHVC1: false)
        case let (nil, a?) where a.kind == .audio:
            let ok = isAudioCompatible(a)
            return Target(mode: .keep, ext: a.ext.lowercased(), compatible: ok, audioOnly: true,
                          incompatibleCodecs: ok ? [] : [audioName(a)], tagHVC1: false)
        default:
            return nil
        }
    }

    public static func videoName(_ f: Format) -> String {
        switch videoCodec(f.vcodec, ext: f.ext).codec {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .av1: return "AV1"
        case .prores: return "ProRes"
        case .vp9: return "VP9"
        case .vp8: return "VP8"
        case .other: return f.vcodec ?? f.ext
        }
    }

    public static func audioName(_ f: Format) -> String {
        switch audioCodec(f.acodec, ext: f.ext).codec {
        case .aac: return "AAC"
        case .ac3: return "AC-3"
        case .eac3: return "E-AC-3"
        case .alac: return "ALAC"
        case .mp3: return "MP3"
        case .opus: return "Opus"
        case .vorbis: return "Vorbis"
        case .flac: return "FLAC"
        case .other: return f.acodec ?? f.ext
        }
    }

    /// Display line under the lists, e.g. "MP4 – QuickTime-kompatibel".
    public static func describe(_ t: Target) -> String {
        let name = t.ext.uppercased()
        if t.audioOnly {
            return t.compatible ? "Nur Audio – \(name)" : "Nur Audio – \(name), nicht QuickTime-kompatibel, weil \(t.incompatibleCodecs.joined(separator: "/"))"
        }
        if t.compatible { return "\(name) – QuickTime-kompatibel" }
        return "\(name) – nicht QuickTime-kompatibel, weil \(t.incompatibleCodecs.joined(separator: "/"))"
    }
}
