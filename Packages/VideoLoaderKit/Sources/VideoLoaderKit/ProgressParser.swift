import Foundation

/// Reads yt-dlp's output lines (Plan: `YTP…`, `YTM…`, `YTF…`). `YTP` and `YTF` come on stdout,
/// `YTM` and errors on stderr (checked with a real run).
public struct ProgressParser: Sendable {
    public enum Event: Sendable, Equatable {
        /// Download progress of one part.
        case progress(formatID: String, fraction: Double?, speed: Double?, eta: Int?, finished: Bool)
        /// A post-processor runs (Merger, VideoRemuxer, FixupM4a, MoveFiles …).
        case postprocessor(String)
        /// Final file path.
        case file(String)
        /// `ERROR: …`
        case error(String)
        /// `WARNING: …`
        case warning(String)
    }

    public init() {}

    public func parse(_ line: String) -> Event? {
        let line = line.trimmingCharacters(in: .newlines)
        if line.hasPrefix(CommandBuilder.progressMarker) {
            return parseProgress(String(line.dropFirst(CommandBuilder.progressMarker.count)))
        }
        if line.hasPrefix(CommandBuilder.postprocessMarker) {
            let name = String(line.dropFirst(CommandBuilder.postprocessMarker.count)).trimmingCharacters(in: .whitespaces)
            return name.isEmpty || name == "NA" ? nil : .postprocessor(name)
        }
        if line.hasPrefix(CommandBuilder.fileMarker) {
            let path = String(line.dropFirst(CommandBuilder.fileMarker.count))
            return path.isEmpty ? nil : .file(path)
        }
        if line.hasPrefix("ERROR:") {
            return .error(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
        }
        if line.hasPrefix("WARNING:") {
            return .warning(line.dropFirst(8).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    func parseProgress(_ s: String) -> Event? {
        // JSON, then "|" and the format id. The JSON may itself contain "|" (in file names), so split at the last one.
        guard let bar = s.lastIndex(of: "|") else { return nil }
        let json = s[..<bar]
        let formatID = String(s[s.index(after: bar)...])
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let status = obj["status"] as? String
        let downloaded = num(obj["downloaded_bytes"])
        let total = num(obj["total_bytes"]) ?? num(obj["total_bytes_estimate"])
        var fraction: Double?
        if let d = downloaded, let t = total, t > 0 {
            fraction = min(1, max(0, d / t))
        } else if let i = num(obj["fragment_index"]), let n = num(obj["fragment_count"]), n > 0 {
            fraction = min(1, max(0, i / n))
        }
        if status == "finished" { fraction = 1 }
        let eta = num(obj["eta"]).map { Int($0.rounded()) }
        return .progress(formatID: formatID, fraction: fraction, speed: num(obj["speed"]), eta: eta, finished: status == "finished")
    }

    private func num(_ v: Any?) -> Double? {
        (v as? NSNumber)?.doubleValue
    }

    /// Phase from the format id of a progress line (video part, audio part) or from the post-processor.
    public static func phase(forFormatID id: String, choice: FormatChoice?) -> Phase {
        guard let choice else { return .video }
        if let a = choice.audioID, a == id { return choice.videoID == nil ? .audio : .audio }
        return .video
    }

    public static func phase(forPostprocessor name: String) -> Phase {
        name.lowercased() == "merger" ? .merging : .postprocessing
    }
}
