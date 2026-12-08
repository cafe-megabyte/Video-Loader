import Foundation
import Testing
@testable import VideoLoaderKit

@Suite("ProgressParser")
struct ProgressTests {
    let parser = ProgressParser()

    @Test("YTP line from a real run")
    func realProgressLine() throws {
        // Shortened copy of a real line; the file name contains a "|"-like character and quotes.
        let line = #"YTP{"status": "downloading", "downloaded_bytes": 3072, "total_bytes": 8310829, "filename": "/x/001 - Eggs | Jamie.f134.mp4", "eta": 5, "speed": 1432770.14, "elapsed": 0.18}|134"#
        guard case let .progress(id, fraction, speed, eta, finished)? = parser.parse(line) else {
            Issue.record("not parsed"); return
        }
        #expect(id == "134")
        #expect(abs((fraction ?? 0) - 3072.0 / 8310829.0) < 1e-9)
        #expect(speed == 1432770.14)
        #expect(eta == 5)
        #expect(!finished)
    }

    @Test("HLS: progress by fragments, finished = 1")
    func fragments() {
        let l1 = #"YTP{"status": "downloading", "downloaded_bytes": 100, "fragment_index": 3, "fragment_count": 12}|270"#
        let l2 = #"YTP{"status": "finished", "downloaded_bytes": 100}|270"#
        if case let .progress(_, f, _, _, _)? = parser.parse(l1) { #expect(f == 0.25) } else { Issue.record("l1") }
        if case let .progress(_, f, _, _, done)? = parser.parse(l2) { #expect(f == 1); #expect(done) } else { Issue.record("l2") }
    }

    @Test("YTM, YTF, errors")
    func otherLines() {
        #expect(parser.parse("YTMMerger") == .postprocessor("Merger"))
        #expect(parser.parse("YTMNA") == nil)
        #expect(parser.parse("YTF/D/x.mp4") == .file("/D/x.mp4"))
        #expect(parser.parse("ERROR: [youtube] x: Video unavailable") == .error("[youtube] x: Video unavailable"))
        #expect(parser.parse("[download] something") == nil)
        #expect(ProgressParser.phase(forPostprocessor: "Merger") == .merging)
        #expect(ProgressParser.phase(forPostprocessor: "MoveFiles") == .postprocessing)
        let c = FormatChoice(videoID: "137", audioID: "140")
        #expect(ProgressParser.phase(forFormatID: "137", choice: c) == .video)
        #expect(ProgressParser.phase(forFormatID: "140", choice: c) == .audio)
    }
}

@Suite("Wire protocol")
struct ProtocolTests {
    @Test("Snapshot and command survive encoding")
    func roundTrip() throws {
        let job = Job(url: "https://x", title: "T", origin: Origin(kind: .device, name: "iPhone"), folder: "Download · 2026-12-01 · 18-30-00",
                      choice: FormatChoice(videoID: "137", audioID: "140"),
                      formats: [fmt("137", .video, v: "avc1", w: 1920, h: 1080)], playlist: PlaylistPosition(index: 1, count: 3, playlistURL: "p"))
        let snap = Snapshot(version: 7, masterID: "M1", masterName: "Mac mini", jobs: [job],
                            settings: MasterSettings(baseFolder: "/D", shareURL: nil, maxConcurrent: 3, languageOrder: AudioLanguage.defaultOrder, socketTimeout: 30),
                            tools: ToolVersions(ytdlp: "2026.11.23"))
        let data = try WireProtocol.makeEncoder().encode(snap)
        let back = try WireProtocol.makeDecoder().decode(Snapshot.self, from: data)
        // Dates travel as milliseconds: equal up to < 1 ms.
        var normalized = back.jobs
        for i in normalized.indices { normalized[i].createdAt = snap.jobs[i].createdAt }
        #expect(normalized == snap.jobs)
        #expect(abs(back.jobs[0].createdAt.timeIntervalSince(snap.jobs[0].createdAt)) < 0.001)
        #expect(back.v == WireProtocol.version)
        let cmd = Command.retry(job.id, alt: true)
        let c2 = try WireProtocol.makeDecoder().decode(Command.self, from: WireProtocol.makeEncoder().encode(cmd))
        #expect(c2 == cmd)
        let json = String(decoding: try WireProtocol.makeEncoder().encode(cmd), as: UTF8.self)
        #expect(json.contains(#""kind":"retry""#))
    }
}
