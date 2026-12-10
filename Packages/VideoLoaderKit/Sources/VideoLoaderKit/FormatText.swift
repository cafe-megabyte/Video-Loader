import Foundation

/// Display texts for formats, jobs and sizes – shared by the Mac and the iOS sheet.
public enum FormatText {
    static let german = Locale(identifier: "de_DE")

    /// "gerade eben", "vor 5 Min.", "vor 3 Std.", otherwise date and time – as in the web app's session list.
    public static func relative(_ date: Date, now: Date = .now) -> String {
        let s = Int(now.timeIntervalSince(date).rounded())
        if s < 60 { return "gerade eben" }
        if s < 3600 { return "vor \(s / 60) Min." }
        if s < 86400 { return "vor \(s / 3600) Std." }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(german))
    }

    public static func videoLabel(_ f: Format) -> String {
        var parts: [String] = []
        if let w = f.width, let h = f.height { parts.append("\(w)×\(h)") } else if let h = f.height { parts.append("\(h)p") }
        if let fps = f.fps { parts.append("\(Int(fps.rounded())) fps") }
        parts.append(CompatibilityTable.videoName(f))
        if let r = f.vbr ?? f.tbr { parts.append(bitrate(r)) }
        if let dr = f.dynamicRange, dr != "SDR" { parts.append(dr) }
        if f.kind == .combined { parts.append("mit Ton") }
        if f.isSignLanguage { parts.append("Gebärdensprache") }
        if let p = f.proto, p.hasPrefix("m3u8") { parts.append("HLS") }
        if let s = f.filesize { parts.append(sizeText(f, size(s))) }
        return parts.joined(separator: " · ")
    }

    public static func audioLabel(_ f: Format) -> String {
        var parts: [String] = []
        var lang = languageName(f.language) ?? "Sprache ?"
        if f.isOriginal { lang += " (Original)" }
        if f.isAutoDub { lang += " (automatisch synchronisiert)" }
        if f.isDescriptive { lang += " (Audiodeskription)" }
        parts.append(lang)
        parts.append(CompatibilityTable.audioName(f))
        if let r = f.abr ?? f.tbr { parts.append(bitrate(r)) }
        if f.isDRC { parts.append("DRC") }
        if let p = f.proto, p.hasPrefix("m3u8") { parts.append("HLS") }
        if let s = f.filesize { parts.append(sizeText(f, size(s))) }
        return parts.joined(separator: " · ")
    }

    public static func languageName(_ code: String?) -> String? {
        guard let code, let primary = FormatSelector.primaryLanguage(code) else { return nil }
        let name = german.localizedString(forLanguageCode: primary) ?? code
        let region = code.split(whereSeparator: { $0 == "-" || $0 == "_" }).dropFirst().first.map(String.init)
        if let region, region.count == 2, let r = german.localizedString(forRegionCode: region.uppercased()) {
            return "\(name) (\(r))"
        }
        return name
    }

    /// Estimates are marked with "≈".
    static func sizeText(_ f: Format, _ text: String) -> String { f.sizeEstimated == true ? "≈ " + text : text }
    static func bitrateText(_ f: Format, _ kbps: Double) -> String { f.bitrateEstimated ? "≈ " + bitrate(kbps) : bitrate(kbps) }

    /// kbit/s value from yt-dlp.
    public static func bitrate(_ kbps: Double) -> String {
        kbps >= 1000 ? String(format: "%.1f Mbit/s", kbps / 1000).replacingOccurrences(of: ".", with: ",")
            : "\(Int(kbps.rounded())) kbit/s"
    }

    public static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Table cells: like `size`, but without the decimal from 100 units up ("587 MB", "24,9 MB").
    public static func shortSize(_ bytes: Int64) -> String {
        let units = ["Byte", "KB", "MB", "GB", "TB"]
        var v = Double(bytes), i = 0
        while v >= 1000, i < units.count - 1 { v /= 1000; i += 1 }
        let n = i == 0 || v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v).replacingOccurrences(of: ".", with: ",")
        return "\(n) \(units[i])"
    }

    /// Shown with a copied direct format URL (Mac, iOS, web app).
    public static let directURLNote = "In die Zwischenablage kopiert. Die URL gilt nur befristet, und manche Seiten (z. B. YouTube) "
        + "liefern sie nur an die IP-Adresse des Server-Macs aus."

    public static func speed(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    public static func eta(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    public static func state(_ job: Job) -> String {
        switch job.state {
        case .waiting: return "Wartet"
        case .analyzing: return "Analysiert"
        case .downloading:
            switch job.phase {
            case .video?: return "Lädt · Video"
            case .audio?: return "Lädt · Audio"
            case .merging?: return "Lädt · Zusammenführen"
            case .postprocessing?: return "Lädt · Nachbearbeitung"
            case nil: return "Lädt"
            }
        case .finished: return "Fertig"
        case .failed: return "Fehlgeschlagen"
        case .cancelled: return "Abgebrochen"
        }
    }

    /// "12 % · 3,4 MB/s · noch 1:23"
    public static func progressLine(_ job: Job) -> String? {
        guard job.state == .downloading else { return nil }
        var parts: [String] = []
        if let p = job.progress { parts.append("\(Int((p * 100).rounded())) %") }
        if let s = job.speed, s > 0 { parts.append(speed(s)) }
        if let e = job.eta { parts.append("noch " + eta(e)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Cells (format tables on the Mac, two-line rows on iOS)

/// One format split into display cells. Empty strings mean "no value" (a column whose cells are all empty is hidden).
/// The numeric keys sort the Mac table; missing values sort as -1.
public struct FormatCells: Sendable, Hashable {
    /// Section on iOS: "1080p" for video, "Deutsch (Original)" for audio.
    public var group: String
    /// "1920×1080" (video) or "Deutsch (Österreich)" (audio).
    public var title: String
    public var fps: String
    /// "H.264"; "H.264?" when only guessed from the file extension.
    public var codec: String
    /// QuickTime plays the codec (MP4); otherwise MKV.
    public var codecCompatible: Bool
    /// The codec is guessed from the extension (yt-dlp names none): shown grey and outlined.
    public var codecGuessed = false
    /// "Kein Video" / "Kein Audio".
    public var isPlaceholder = false
    public var bitrate: String
    public var size: String
    /// "HDR10", "mit Ton", "Original", "DRC", "HLS" …
    public var hints: [String]
    /// The hints the group does not already say (audio: without Original/Auto-Synchronisation/Audiodeskription).
    public var detailHints: [String]

    public var pixelsKey: Double
    public var isVideo = false
    public var fpsKey: Double
    public var bitrateKey: Double
    public var sizeKey: Double

    public var hintsText: String { hints.joined(separator: " · ") }

    /// iOS and web: the hints as small labels next to the codec ("mit Ton", "HLS", "DRC" …).
    public var tags: [String] { detailHints }

    /// A row without values, e.g. "Kein Video".
    public static func placeholder(_ title: String) -> FormatCells {
        var c = FormatCells(group: "", title: title, fps: "", codec: "", codecCompatible: true, bitrate: "", size: "", hints: [],
                            detailHints: [], pixelsKey: -1, fpsKey: -1, bitrateKey: -1, sizeKey: -1)
        c.isPlaceholder = true
        return c
    }

    /// iOS first line: "1920×1080 · 24 fps", "1080p · ? fps" (video) or the bitrate, "? kbit/s" (audio).
    public var headline: String {
        if isVideo {
            return [title, fps.isEmpty ? "" : "\(fps) fps"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return bitrate.isEmpty ? "? kbit/s" : bitrate
    }

    /// iOS second line, numbers only and always in the same place: "3,7 Mbit/s · ≈ 282 MB" (video), the size
    /// (audio); "–" where a value is missing. The hints are `tags`.
    public var detailLine: String {
        if isPlaceholder { return "" }
        let size = self.size.isEmpty ? "–" : self.size
        return isVideo ? "\(bitrate.isEmpty ? "–" : bitrate) · \(size)" : size
    }
}

extension FormatText {
    public static func videoCells(_ f: Format) -> FormatCells {
        var title = ""
        if let w = f.width, let h = f.height { title = "\(w)×\(h)" } else if let h = f.height { title = "\(h)p" }
        // The shorter side names the class, so portrait 1080×1920 is "1080p" too.
        let short = [f.width, f.height].compactMap { $0 }.min()
        let group = short.map { "\($0)p" } ?? "Auflösung ?"
        var hints: [String] = []
        if let dr = f.dynamicRange, dr != "SDR" { hints.append(dr) }
        if f.kind == .combined { hints.append("mit Ton") }
        if f.isSignLanguage { hints.append("Gebärdensprache") }
        if f.kind == .combined, f.isDescriptive { hints.append("Audiodeskription") }
        if let p = f.proto, p.hasPrefix("m3u8") { hints.append("HLS") }
        let rate = f.vbr ?? f.tbr
        let guessed = !CompatibilityTable.videoCodec(f.vcodec, ext: f.ext).known
        var cells = FormatCells(
            group: group, title: title.isEmpty ? "?" : title,
            fps: f.fps.map { "\(Int($0.rounded()))" } ?? "?",
            codec: CompatibilityTable.videoName(f) + (guessed ? "?" : ""), codecCompatible: CompatibilityTable.isCompatible(f),
            bitrate: rate.map { bitrateText(f, $0) } ?? "", size: f.filesize.map { sizeText(f, shortSize($0)) } ?? "",
            hints: hints, detailHints: hints,
            pixelsKey: f.width == nil && f.height == nil ? -1 : Double(f.pixels), fpsKey: f.fps ?? -1,
            bitrateKey: rate ?? -1, sizeKey: f.filesize.map(Double.init) ?? -1)
        cells.isVideo = true
        cells.codecGuessed = guessed
        return cells
    }

    public static func audioCells(_ f: Format) -> FormatCells {
        let name = languageName(f.language) ?? "Sprache ?"
        var group = name
        var hints: [String] = []
        if f.isOriginal { group += " (Original)"; hints.append("Original") }
        if f.isAutoDub { group += " (automatisch synchronisiert)"; hints.append("Auto-Synchronisation") }
        if f.isDescriptive { group += " (Audiodeskription)"; hints.append("Audiodeskription") }
        var technical: [String] = []
        if f.isDRC { technical.append("DRC") }
        if let p = f.proto, p.hasPrefix("m3u8") { technical.append("HLS") }
        hints += technical
        let rate = f.abr ?? f.tbr
        let guessed = !CompatibilityTable.audioCodec(f.acodec, ext: f.ext).known
        var cells = FormatCells(
            group: group, title: name, fps: "",
            codec: CompatibilityTable.audioName(f) + (guessed ? "?" : ""), codecCompatible: CompatibilityTable.isAudioCompatible(f),
            bitrate: rate.map { bitrateText(f, $0) } ?? "", size: f.filesize.map { sizeText(f, shortSize($0)) } ?? "",
            hints: hints, detailHints: technical,
            pixelsKey: -1, fpsKey: -1, bitrateKey: rate ?? -1, sizeKey: f.filesize.map(Double.init) ?? -1)
        cells.codecGuessed = guessed
        return cells
    }

    /// Consecutive groups in the order of `formats` (already ranked): a group appears where its best entry is.
    public static func grouped(_ formats: [Format], by cells: (Format) -> FormatCells) -> [(group: String, formats: [Format])] {
        var order: [String] = []
        var members: [String: [Format]] = [:]
        for f in formats {
            let g = cells(f).group
            if members[g] == nil { order.append(g) }
            members[g, default: []].append(f)
        }
        return order.map { ($0, members[$0]!) }
    }
}
