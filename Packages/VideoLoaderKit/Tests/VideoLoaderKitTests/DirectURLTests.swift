import Foundation
import Testing
@testable import VideoLoaderKit

@Suite("Direct format URLs")
struct DirectURLTests {
    static let json = """
    {"id": "x", "title": "T", "webpage_url": "https://example.com/w", "formats": [
      {"format_id": "sb0", "ext": "mhtml", "vcodec": "none", "acodec": "none", "url": "https://img.example/sb"},
      {"format_id": "140", "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2", "abr": 129, "url": "https://media.example/a?sig=1"},
      {"format_id": "137", "ext": "mp4", "vcodec": "avc1", "acodec": "none", "height": 1080, "width": 1920, "url": "https://media.example/v"},
      {"format_id": "hls-1", "ext": "mp4", "vcodec": "avc1", "acodec": "mp4a", "protocol": "m3u8_native", "url": "https://media.example/p.m3u8"},
      {"format_id": "odd", "ext": "mp4", "vcodec": "avc1", "acodec": "mp4a", "url": "rtmp://media.example/live"}
    ]}
    """

    @Test("Parser keeps only http(s) URLs of valid formats, ProbeResult passes them on")
    func parse() throws {
        let v = try FormatParser.parseVideo(Data(Self.json.utf8))
        #expect(v.formatURLs == ["140": "https://media.example/a?sig=1", "137": "https://media.example/v",
                                 "hls-1": "https://media.example/p.m3u8"])
        let p = try #require(ProbeAssembler.assemble(url: "u", video: v, playlist: nil, selector: FormatSelector(), alt: false, ytdlpVersion: nil))
        #expect(p.directURL("137") == "https://media.example/v")
        #expect(p.directURL("odd") == nil)
        #expect(p.directURL(nil) == nil)
        // Round trip over the wire; jobs keep no URLs (they live only in the probe result).
        let back = try WireProtocol.makeDecoder().decode(ProbeResult.self, from: WireProtocol.makeEncoder().encode(p))
        #expect(back.formatURLs == p.formatURLs)
        let start = StartRequest.from(probe: p, choice: FormatChoice(videoID: "137", audioID: "140"), wholePlaylist: false,
                                      origin: Origin(kind: .device, name: "x"))
        #expect(!String(decoding: try WireProtocol.makeEncoder().encode(start), as: UTF8.self).contains("media.example"))
    }

    @Test("Older masters without formatURLs")
    func olderMaster() throws {
        let v = try FormatParser.parseVideo(Data(Self.json.utf8))
        var p = try #require(ProbeAssembler.assemble(url: "u", video: v, playlist: nil, selector: FormatSelector(), alt: false, ytdlpVersion: nil))
        p.formatURLs = nil
        let data = try WireProtocol.makeEncoder().encode(p)
        #expect(!String(decoding: data, as: UTF8.self).contains("formatURLs"))
        #expect(try WireProtocol.makeDecoder().decode(ProbeResult.self, from: data).directURL("137") == nil)
    }
}
