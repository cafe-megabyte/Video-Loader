import Foundation
import Testing
@testable import VideoLoaderKit

@Suite("Container table and command line")
struct CommandTests {
    let builder = CommandBuilder(helpersPath: "/App/Contents/Helpers", socketTimeout: 30)

    func args(_ choice: FormatChoice, _ formats: [Format]) throws -> [String] {
        let t = try #require(CompatibilityTable.target(video: formats.first { $0.id == choice.videoID },
                                                       audio: formats.first { $0.id == choice.audioID }))
        return CommandBuilder.formatArguments(choice: choice, target: t)
    }

    @Test("Table of container arguments")
    func containerTable() throws {
        let h264 = fmt("137", .video, v: "avc1.640028", w: 1920, h: 1080)
        let vp9 = fmt("248", .video, v: "vp9", ext: "webm", w: 1920, h: 1080)
        let hevc = fmt("hevc", .video, v: "hev1.1.6.L150", w: 1920, h: 1080)
        let aac = fmt("140", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        let opus = fmt("251", .audio, a: "opus", ext: "webm", abr: 160)
        let combinedMP4 = fmt("18", .combined, v: "avc1.42001E", a: "mp4a.40.2", ext: "mp4", w: 640, h: 360)
        let combinedMOV = fmt("mov", .combined, v: "avc1", a: "mp4a.40.2", ext: "mov", w: 640, h: 360)
        let combinedWebm = fmt("43", .combined, v: "vp8", a: "vorbis", ext: "webm", w: 640, h: 360)
        let combinedMKV = fmt("mk", .combined, v: "vp9", a: "opus", ext: "mkv", w: 640, h: 360)
        let all = [h264, vp9, hevc, aac, opus, combinedMP4, combinedMOV, combinedWebm, combinedMKV]

        #expect(try args(FormatChoice(videoID: "137", audioID: "140"), all) == ["-f", "137+140", "--merge-output-format", "mp4"])
        #expect(try args(FormatChoice(videoID: "137", audioID: "251"), all) == ["-f", "137+251", "--merge-output-format", "mkv"])
        #expect(try args(FormatChoice(videoID: "248", audioID: "140"), all) == ["-f", "248+140", "--merge-output-format", "mkv"])
        #expect(try args(.combined("18"), all) == ["-f", "18"])
        #expect(try args(.combined("mov"), all) == ["-f", "mov", "--remux-video", "mp4"])
        #expect(try args(.combined("43"), all) == ["-f", "43", "--remux-video", "mkv"])
        #expect(try args(.combined("mk"), all) == ["-f", "mk"])
        #expect(try args(FormatChoice(videoID: "137", audioID: nil), all) == ["-f", "137"])
        #expect(try args(FormatChoice(videoID: "248", audioID: nil), all) == ["-f", "248"])
        #expect(try args(FormatChoice(videoID: "hevc", audioID: "140"), all)
            == ["-f", "hevc+140", "--merge-output-format", "mp4", "--ppa", "Merger+ffmpeg_o:-tag:v hvc1"])
    }

    @Test("audio only → no remux")
    func audioOnlyKeepsContainer() throws {
        let opus = fmt("251", .audio, a: "opus", ext: "webm", abr: 160)
        let aac = fmt("140", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        #expect(try args(FormatChoice(videoID: nil, audioID: "251"), [opus]) == ["-f", "251"])
        #expect(try args(FormatChoice(videoID: nil, audioID: "140"), [aac]) == ["-f", "140"])
        let t = try #require(CompatibilityTable.target(video: nil, audio: aac))
        #expect(CompatibilityTable.describe(t) == "Nur Audio – M4A")
    }

    @Test("Target display")
    func targetDescription() throws {
        let vp9 = fmt("248", .video, v: "vp9", ext: "webm", w: 1920, h: 1080)
        let opus = fmt("251", .audio, a: "opus", ext: "webm", abr: 160)
        let h264 = fmt("137", .video, v: "avc1", w: 1920, h: 1080)
        let aac = fmt("140", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        #expect(CompatibilityTable.describe(try #require(CompatibilityTable.target(video: vp9, audio: opus)))
            == "MKV – nicht QuickTime-kompatibel, weil VP9/Opus")
        #expect(CompatibilityTable.describe(try #require(CompatibilityTable.target(video: h264, audio: aac)))
            == "MP4 – QuickTime-kompatibel")
    }

    @Test("complete download command")
    func fullDownloadCommand() throws {
        let v = fmt("137", .video, v: "avc1", w: 1920, h: 1080)
        let a = fmt("140", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        let line = try builder.downloadArguments(url: "https://youtu.be/x", folder: "/D/Download · 2026-12-01 · 18-30-00",
                                                  prefix: "007 - ", choice: FormatChoice(videoID: "137", audioID: "140"), formats: [v, a])
        #expect(line.starts(with: ["--ignore-config", "--no-cache-dir"]))
        #expect(line.contains("--no-mtime"))
        #expect(line.contains("--no-overwrites"))
        #expect(line.contains("--no-hls-use-mpegts"))
        #expect(line.suffix(2) == ["--", "https://youtu.be/x"])
        let o = try #require(line.firstIndex(of: "-o"))
        #expect(line[o + 1] == "007 - %(title)s.%(ext)s")
        let js = try #require(line.firstIndex(of: "--js-runtimes"))
        #expect(line[js + 1] == "quickjs:/App/Contents/Helpers/qjs")
        #expect(throws: CommandBuilder.BuildError.invalidChoice) {
            try builder.downloadArguments(url: "u", folder: "/", prefix: "", choice: FormatChoice(videoID: "x", audioID: nil), formats: [v])
        }
    }

    @Test("playlist prefix 001 - / 0001 - above 999")
    func playlistPrefix() {
        #expect(PlaylistPosition(index: 1, count: 12, playlistURL: "").filePrefix == "001 - ")
        #expect(PlaylistPosition(index: 42, count: 999, playlistURL: "").filePrefix == "042 - ")
        #expect(PlaylistPosition(index: 7, count: 1000, playlistURL: "").filePrefix == "0007 - ")
        #expect(CommandBuilder.escapeTemplateLiteral("100% - ") == "100%% - ")
    }

    @Test("Analysis commands")
    func probeCommands() {
        let p = builder.probeArguments(url: "https://x")
        #expect(p.starts(with: ["-J", "--ignore-config", "--no-cache-dir", "--no-playlist", "--flat-playlist"]))
        #expect(builder.flatPlaylistArguments(url: "https://x").contains("--flat-playlist"))
    }
}

@Suite("Playlists and probe assembly")
struct PlaylistTests {
    @Test("playlist recognized")
    func playlistRecognized() throws {
        let p = try Fixture.playlist("yt_playlist_flat")
        #expect(p.count == 3)
        #expect(p.entries.allSatisfy { $0.url.hasPrefix("https://www.youtube.com/watch?v=") })
        #expect(ProbeAssembler.plan(for: "https://www.youtube.com/playlist?list=PLx") == .playlist)
        #expect(ProbeAssembler.plan(for: "https://www.youtube.com/watch?v=abc&list=PLx") == .videoAndPlaylist)
        #expect(ProbeAssembler.plan(for: "https://www.youtube.com/watch?v=abc") == .video)
        let r = try #require(ProbeAssembler.assemble(url: "u", video: nil, playlist: p, selector: FormatSelector(), alt: false, ytdlpVersion: nil))
        #expect(r.kind == .playlist)
        #expect(r.suggestion == nil)
    }

    @Test("watch?v&list: video and playlist in one result")
    func videoInPlaylist() throws {
        let v = try Fixture.video("yt_watch_list_video")
        let p = try Fixture.playlist("yt_watch_list_flat")
        let r = try #require(ProbeAssembler.assemble(url: "u", video: v, playlist: p, selector: FormatSelector(), alt: true, ytdlpVersion: "2026.11.23"))
        #expect(r.kind == .videoInPlaylist)
        #expect(r.playlist?.count == 3)
        #expect(r.suggestion != nil)
        #expect(r.useAlternativeVersion)
        let whole = StartRequest.from(probe: r, choice: r.suggestion, wholePlaylist: true, origin: Origin(kind: .mac, name: "M"))
        #expect(whole.choice == nil)
        #expect(whole.playlist?.entries.count == 3)
        let one = StartRequest.from(probe: r, choice: r.suggestion, wholePlaylist: false, origin: Origin(kind: .mac, name: "M"))
        #expect(one.formats.count == 2)
    }

    @Test("reduced ProbeResult stays small")
    func probeResultIsSmall() throws {
        let v = try Fixture.video("yt_multilang_dubs")
        let r = try #require(ProbeAssembler.assemble(url: "u", video: v, playlist: nil, selector: FormatSelector(), alt: false, ytdlpVersion: nil))
        let data = try WireProtocol.makeEncoder().encode(r)
        #expect(data.count < 150_000)
        let back = try WireProtocol.makeDecoder().decode(ProbeResult.self, from: data)
        #expect(back == r)
    }
}
