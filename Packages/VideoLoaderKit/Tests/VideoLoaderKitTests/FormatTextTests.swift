import Foundation
import Testing
@testable import VideoLoaderKit

@Suite("Format cells (Mac table, iOS rows)")
struct FormatCellTests {
    @Test("Video: cells, group by shorter side, hints")
    func videoCells() {
        let f = fmt("v", .video, v: "avc1", w: 1080, h: 1920, fps: 29.97, vbr: 4700)
        let c = FormatText.videoCells(f)
        #expect(c.title == "1080×1920")
        #expect(c.group == "1080p", "portrait counts by the shorter side")
        #expect(c.fps == "30")
        #expect(c.codec == "H.264")
        #expect(c.codecCompatible)
        #expect(c.bitrate == "4,7 Mbit/s")
        #expect(c.headline == "1080×1920 · 30 fps")
        #expect(c.detailLine == "4,7 Mbit/s · –", "numbers only, bitrate · size, – when missing")
        #expect(!c.codecGuessed)
        let k = FormatText.videoCells(fmt("k", .combined, v: "vp9", a: "opus", ext: "webm", w: 1280, h: 720))
        #expect(k.hints == ["mit Ton"])
        #expect(k.tags == ["mit Ton"])
        #expect(!k.codecCompatible)
    }

    @Test("Audio: language as group, only technical hints on line 2")
    func audioCells() {
        let f = fmt("a", .audio, a: "mp4a.40.2", ext: "m4a", abr: 129, lang: "en-US", note: "English original")
        let c = FormatText.audioCells(f)
        #expect(c.group.hasSuffix("(Original)"))
        #expect(c.hints.contains("Original"))
        #expect(!c.detailHints.contains("Original"))
        #expect(c.headline == "129 kbit/s")
        #expect(c.fps.isEmpty)
        let unknown = FormatText.audioCells(fmt("b", .audio, a: "opus", ext: "webm"))
        #expect(unknown.headline == "? kbit/s")
        #expect(unknown.detailLine == "–")
        #expect(unknown.bitrateKey == -1)
    }

    /// Fixture like youporn.com: HLS with codecs and fps; MP4 links with a nominal bitrate from the file name
    /// ("1080P_4000K") and yt-dlp's filesize_approx = tbr × duration.
    @Test("estimates with ≈, guessed codec with ?, missing fps as ?")
    func estimates() throws {
        let v = try Fixture.video("hls_and_nominal_mp4")
        let mp4 = try #require(v.formats.first { $0.id == "1080p-4000k" })
        let hls = try #require(v.formats.first { $0.id == "hls-3743" })
        #expect(mp4.sizeEstimated == true)
        #expect(mp4.bitrateEstimated)
        #expect(hls.filesize == 282_166_313, "tbr × duration")
        #expect(hls.sizeEstimated == true)
        #expect(!hls.bitrateEstimated)
        let m = FormatText.videoCells(mp4)
        #expect(m.headline == "1080p · ? fps")
        #expect(m.codec == "H.264?")
        #expect(m.codecGuessed)
        #expect(m.detailLine == "≈ 4,0 Mbit/s · ≈ 302 MB")
        let h = FormatText.videoCells(hls)
        #expect(h.headline == "1920×1080 · 30 fps")
        #expect(h.codec == "H.264")
        #expect(h.detailLine == "3,7 Mbit/s · ≈ 282 MB")
        #expect(FormatCells.placeholder("–").detailLine.isEmpty)
    }

    @Test("reason for the suggestion at the same resolution")
    func suggestionReason() throws {
        let v = try Fixture.video("hls_and_nominal_mp4")
        let p = try #require(ProbeAssembler.assemble(url: "u", video: v, playlist: nil, selector: FormatSelector(),
                                                     alt: false, ytdlpVersion: nil))
        #expect(p.suggestion?.videoID == "hls-3743")
        #expect(p.suggestionReason(for: .bestQuality) == "★ Bei gleicher Auflösung entscheidet: Bildrate bekannt (30 fps)")
        let rivals = [fmt("a", .video, v: "avc1", w: 1920, h: 1080, fps: 30, vbr: 3000),
                      fmt("b", .video, v: "avc1", w: 1920, h: 1080, fps: 60, vbr: 5000),
                      fmt("c", .video, v: "vp9", ext: "webm", w: 1920, h: 1080, fps: 60, vbr: 6000),
                      fmt("d", .video, v: "avc1", w: 1280, h: 720, fps: 60, vbr: 2000)]
        func reason(_ id: String, _ among: [Format], _ mode: SelectionMode = .bestQuality) -> String? {
            FormatSelector.videoReason(among.first { $0.id == id }!, among: among, mode: mode)
        }
        #expect(reason("b", Array(rivals[0...1])) == "höhere Bildrate (60 statt 30 fps)")
        #expect(reason("b", Array(rivals[1...2])) == "Codec H.264 statt VP9")
        #expect(reason("d", rivals) == nil, "nothing else has 720p")
        let pair = [fmt("x", .video, v: "avc1", w: 1920, h: 1080, fps: 30, vbr: 4000),
                    fmt("y", .video, v: "avc1", w: 1920, h: 1080, fps: 30, vbr: 2500)]
        #expect(reason("x", pair) == "höhere Datenrate (4,0 Mbit/s statt 2,5 Mbit/s)")
    }

    @Test("groups in the order of their best entry")
    func grouping() {
        let f = [fmt("1", .video, v: "avc1", w: 1920, h: 1080), fmt("2", .video, v: "avc1", w: 1280, h: 720),
                 fmt("3", .video, v: "vp9", w: 1920, h: 1080)]
        let g = FormatText.grouped(f, by: FormatText.videoCells)
        #expect(g.map(\.group) == ["1080p", "720p"])
        #expect(g[0].formats.map(\.id) == ["1", "3"])
    }

    @Test("short sizes", arguments: [(Int64(586_800_000), "587 MB"), (Int64(24_900_000), "24,9 MB"),
                                      (Int64(512), "512 Byte"), (Int64(1_500_000_000), "1,5 GB")])
    func shortSize(bytes: Int64, text: String) {
        #expect(FormatText.shortSize(bytes) == text)
    }
}
