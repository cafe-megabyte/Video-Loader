import Foundation
@testable import VideoLoaderKit

enum Fixture {
    static func data(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") else {
            throw NSError(domain: "Fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing fixture \(name)"])
        }
        return try Data(contentsOf: url)
    }

    static func video(_ name: String) throws -> FormatParser.VideoInfo {
        guard case .video(let v) = try FormatParser.parse(data(name)) else {
            throw NSError(domain: "Fixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(name) is no video"])
        }
        return v
    }

    static func playlist(_ name: String) throws -> PlaylistSummary {
        guard case .playlist(let p) = try FormatParser.parse(data(name)) else {
            throw NSError(domain: "Fixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(name) is no playlist"])
        }
        return p
    }
}

/// Builder for synthetic formats in rule tests.
func fmt(_ id: String, _ kind: FormatKind, v: String? = nil, a: String? = nil, ext: String = "mp4", w: Int? = nil, h: Int? = nil,
         fps: Double? = nil, vbr: Double? = nil, abr: Double? = nil, tbr: Double? = nil, lang: String? = nil, pref: Int? = nil,
         note: String? = nil) -> Format {
    var d: [String: Any] = ["format_id": id, "ext": ext]
    d["vcodec"] = kind == .audio ? "none" : (v.map { $0 as Any } ?? NSNull())
    d["acodec"] = kind == .video ? "none" : (a.map { $0 as Any } ?? NSNull())
    let optional: [(String, Any?)] = [("width", w), ("height", h), ("fps", fps), ("vbr", vbr), ("abr", abr), ("tbr", tbr),
                                      ("language", lang), ("language_preference", pref), ("format_note", note)]
    for (k, value) in optional { if let value { d[k] = value } }
    var f = FormatParser.format(from: d)!
    f.kind = kind
    return f
}
