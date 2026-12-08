#if os(macOS)
import CoreImage
import Foundation
import JavaScriptCore
import Testing
@testable import VideoLoaderKit

/// The web app ports FormatText / CompatibilityTable to JavaScript (Web/app/formats.js) and has its own QR encoder
/// (Web/app/qr.js). These tests run both in JavaScriptCore and compare with the Swift kit on the fixtures.
@Suite("Web app (formats.js, qr.js)")
struct WebAppTests {
    static let appDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Web/app")

    static let videoFixtures = ["ard_mediathek", "generic_single", "vimeo", "yt_autodub", "yt_english_only",
                                "yt_multilang_dubs", "yt_watch_list_video", "zdf_mediathek", "hls_and_nominal_mp4"]

    final class JS {
        let ctx = JSContext()!
        var error: String?

        init(_ files: [String]) throws {
            ctx.exceptionHandler = { [weak self] _, e in self?.error = e?.toString() }
            for f in files {
                ctx.evaluateScript(try String(contentsOf: WebAppTests.appDir.appendingPathComponent(f), encoding: .utf8))
            }
            if let error { throw NSError(domain: "JS", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
        }

        /// Calls `expr` with `args` (JSON values) and returns the result as JSON-compatible Foundation objects.
        func call(_ expr: String, _ args: Any...) -> Any? {
            let fn = ctx.evaluateScript("(\(expr))")!
            let jsArgs = args.map { a -> Any in
                if a is NSNull { return JSValue(nullIn: ctx)! }
                let data = try! JSONSerialization.data(withJSONObject: a, options: [.fragmentsAllowed])
                return ctx.evaluateScript("(\(String(decoding: data, as: UTF8.self)))")!
            }
            let r = fn.call(withArguments: jsArgs)!
            if r.isNull || r.isUndefined { return nil }
            let json = ctx.objectForKeyedSubscript("JSON")!.invokeMethod("stringify", withArguments: [r])!.toString()!
            return try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        }
    }

    static func json<T: Encodable>(_ v: T?) -> Any {
        guard let v else { return NSNull() }
        let data = try! WireProtocol.makeEncoder().encode(v)
        return try! JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func cells(_ c: FormatCells) -> NSDictionary {
        [
            "group": c.group, "title": c.title, "fps": c.fps, "codec": c.codec, "codecCompatible": c.codecCompatible,
            "bitrate": c.bitrate, "size": c.size, "hints": c.hints, "detailHints": c.detailHints, "isVideo": c.isVideo,
            "pixelsKey": c.pixelsKey, "fpsKey": c.fpsKey, "bitrateKey": c.bitrateKey, "sizeKey": c.sizeKey,
            "headline": c.headline, "detailLine": c.detailLine, "hintsText": c.hintsText,
            "codecGuessed": c.codecGuessed, "isPlaceholder": c.isPlaceholder, "tags": c.tags,
        ]
    }

    static func probe(_ name: String) throws -> ProbeResult {
        let v = try Fixture.video(name)
        return ProbeAssembler.assemble(url: "https://example.com/v", video: v, playlist: nil, selector: FormatSelector(),
                                       alt: false, ytdlpVersion: "test")!
    }

    @Test("Cells, target container, MP4 note and order match the kit", arguments: videoFixtures)
    func parity(_ name: String) throws {
        let js = try JS(["formats.js"])
        let p = try Self.probe(name)
        for f in p.formats {
            let swift = f.kind == .audio ? Self.cells(FormatText.audioCells(f)) : Self.cells(FormatText.videoCells(f))
            let fn = f.kind == .audio ? "VLFormats.audioCells" : "VLFormats.videoCells"
            let got = js.call(fn, Self.json(f)) as? NSDictionary
            #expect(got == swift, "\(name) \(f.id): \(String(describing: got)) ≠ \(swift)")
        }
        // Target container for every combination (plus "none").
        let pictures: [Format?] = [nil] + p.formats.filter { $0.kind != .audio }
        let sounds: [Format?] = [nil] + p.formats.filter { $0.kind == .audio }
        for v in pictures {
            for a in sounds {
                let t = CompatibilityTable.target(video: v, audio: a)
                let got = js.call("(v, a) => { const t = VLFormats.target(v, a); return t && VLFormats.describe(t); }",
                                  Self.json(v), Self.json(a)) as? String
                #expect(got == t.map(CompatibilityTable.describe), "\(name) \(v?.id ?? "-")+\(a?.id ?? "-")")
            }
        }
        // MP4 hint, the reason line and the server's order turned into groups.
        for mode in SelectionMode.allCases {
            let s = p.suggestion(for: mode)
            #expect(js.call("(p, m) => VLFormats.suggestionReason(p, m)", Self.json(p), mode.rawValue) as? String
                    == p.suggestionReason(for: mode))
            #expect(js.call("VLFormats.mp4Shortfall", Self.json(s), Self.json(p.formats)) as? String
                    == FormatSelector.mp4Shortfall(s, in: p.formats))
        }
        let videos = FormatSelector().rankedVideos(p.formats.filter { $0.kind != .audio })
        let jsVideos = js.call("(fs, o) => VLFormats.grouped(VLFormats.ranked(fs, o), VLFormats.videoCells).map(g => [g.group, g.formats.map(f => f.id)])",
                               Self.json(p.formats.filter { $0.kind != .audio }), p.videoOrder ?? []) as? [[Any]]
        let swiftVideos = FormatText.grouped(videos, by: FormatText.videoCells).map { [$0.group, $0.formats.map(\.id)] as [Any] }
        #expect(jsVideos.map { $0 as NSArray } == swiftVideos as NSArray)
        // Start request as the Swift side builds it.
        if let c = p.suggestion {
            let swift = Self.json(StartRequest.from(probe: p, choice: c, wholePlaylist: false, origin: Origin(kind: .device, name: "Browser"),
                                                   mode: .bestMP4)) as? NSDictionary
            let got = js.call("(p, c) => VLFormats.startRequest(p, c, false, 'bestMP4')", Self.json(p), Self.json(c)) as? NSDictionary
            #expect(got == swift)
        }
    }

    @Test("Language names, sizes, bitrates, state texts")
    func texts() throws {
        let js = try JS(["formats.js"])
        for code in ["de", "de-DE", "de_AT", "deu", "ger", "en-US", "en-GB", "fr", "pt-BR", "zh-Hans", "ja", "es-419", "xx", "nb", "sv"] {
            #expect(js.call("VLFormats.languageName", code) as? String == FormatText.languageName(code), "\(code)")
        }
        for b: Int64 in [0, 999, 1000, 1500, 99_949, 99_950, 123_456, 999_999, 24_900_000, 587_000_000, 1_234_567_890, 5_000_000_000_000] {
            #expect(js.call("VLFormats.shortSize", b) as? String == FormatText.shortSize(b), "\(b)")
        }
        for k in [0.5, 48, 128.4, 129.6, 999, 1000, 1049, 4700, 12_345.6] {
            #expect(js.call("VLFormats.bitrate", k) as? String == FormatText.bitrate(k), "\(k)")
        }
        for s in [0, 59, 61, 3599, 3600, 7322] {
            #expect(js.call("VLFormats.eta", s) as? String == FormatText.eta(s))
        }
        var job = Job(url: "u", origin: Origin(kind: .mac, name: "M"), folder: "f", choice: nil)
        for state in JobState.allCases {
            job.state = state
            for phase in [nil, Phase.video, .audio, .merging, .postprocessing] {
                job.phase = phase
                job.progress = 0.123
                job.eta = 83
                #expect(js.call("VLFormats.state", Self.json(job)) as? String == FormatText.state(job))
                #expect(js.call("j => VLFormats.progressLine({...j, speed: null})", Self.json(job)) as? String
                        == { var j = job; j.speed = nil; return FormatText.progressLine(j) }())
            }
        }
    }

    @Test("Direct URLs and note text match the kit")
    func directURLs() throws {
        let js = try JS(["formats.js"])
        #expect(js.call("() => VLFormats.directURLNote") as? String == FormatText.directURLNote)
        let v = try FormatParser.parseVideo(Data(DirectURLTests.json.utf8))
        var p = try #require(ProbeAssembler.assemble(url: "u", video: v, playlist: nil, selector: FormatSelector(), alt: false,
                                                     ytdlpVersion: nil))
        p.formatURLs?["evil"] = "javascript:alert(1)" // the web app checks the scheme again
        for id in ["137", "140", "hls-1", "odd", "sb0", "missing"] {
            #expect(js.call("(p, id) => VLFormats.directURL(p, id)", Self.json(p), id) as? String == p.directURL(id), "\(id)")
        }
        #expect(js.call("(p, id) => VLFormats.directURL(p, id)", Self.json(p), "evil") == nil)
        #expect(js.call("(p, id) => VLFormats.directURL(p, id)", Self.json(p), NSNull()) == nil)
        p.formatURLs = nil
        #expect(js.call("(p, id) => VLFormats.directURL(p, id)", Self.json(p), "137") == nil)
    }

    @Test("QR code: all versions 1–10 readable (CIDetector)")
    func qr() throws {
        let js = try JS(["qr.js"])
        var texts = ["videoloader://web-login?c=AbCdEfGhIjKlMnOpQrStUv", "https://vl.example-host.com/#magic=" + String(repeating: "x", count: 43),
                     "A", "Grüße 😀"]
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJ0123456789-_:/?#=")
        for n in [20, 40, 60, 80, 100, 120, 140, 160, 180, 200, 213] {
            texts.append(String((0..<n).map { alphabet[($0 * 7 + n) % alphabet.count] }))
        }
        var versions = Set<Int>()
        for t in texts {
            let m = try #require(js.call("VLQR.matrix", t) as? [[Bool]])
            versions.insert((m.count - 17) / 4)
            #expect(Self.decode(m) == t, "\(t.count) bytes")
        }
        #expect(versions == Set(1...10))
        #expect(js.call("t => { try { VLQR.matrix(t); return 'ok'; } catch (e) { return 'too long'; } }",
                        String(repeating: "x", count: 214)) as? String == "too long")
    }

    static func decode(_ m: [[Bool]]) -> String? {
        let n = m.count, scale = 8, quiet = 4
        let px = (n + 2 * quiet) * scale
        var pixels = [UInt8](repeating: 255, count: px * px)
        for y in 0..<px {
            for x in 0..<px {
                let mx = x / scale - quiet, my = y / scale - quiet
                if mx >= 0, my >= 0, mx < n, my < n, m[my][mx] { pixels[y * px + x] = 0 }
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(width: px, height: px, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: px,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                            decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        return (detector?.features(in: CIImage(cgImage: image)).first as? CIQRCodeFeature)?.messageString
    }
}
#endif
