import Foundation
import Testing
@testable import VideoLoaderKit

@Suite("FormatSelector with real fixtures")
struct FixtureSelectorTests {
    let selector = FormatSelector()

    @Test("German auto-dub is skipped")
    func autoDubSkipped() throws {
        let v = try Fixture.video("yt_autodub")
        let germanHTTPS = try #require(v.formats.first { $0.id == "140-2" })
        #expect(germanHTTPS.isAutoDub, "the https entry has no marker of its own, it inherits it from the HLS entry")
        let s = try #require(selector.suggest(v.formats))
        let audio = try #require(v.formats.first { $0.id == s.choice.audioID })
        #expect(audio.language == "en-US")
        #expect(audio.isOriginal)
        #expect(!audio.isDRC)
        #expect(CompatibilityTable.audioCodec(audio.acodec, ext: audio.ext).codec == .aac, "AAC 129k beats Opus 108k")
    }

    @Test("Human German dub wins")
    func humanGermanDubWins() throws {
        let v = try Fixture.video("yt_multilang_dubs")
        let s = try #require(selector.suggest(v.formats))
        let audio = try #require(v.formats.first { $0.id == s.choice.audioID })
        #expect(FormatSelector.primaryLanguage(audio.language) == "de")
        #expect(!audio.isAutoDub)
    }

    @Test("no German → original")
    func noGermanOriginal() throws {
        let v = try Fixture.video("yt_english_only")
        let s = try #require(selector.suggest(v.formats))
        let audio = try #require(v.formats.first { $0.id == s.choice.audioID })
        #expect(FormatSelector.primaryLanguage(audio.language) == "en")
    }

    @Test("same resolution: H.264 beats AV1 and VP9")
    func h264BeatsAV1AndVP9() throws {
        let v = try Fixture.video("yt_multilang_dubs")
        let s = try #require(selector.suggest(v.formats))
        let video = try #require(v.formats.first { $0.id == s.choice.videoID })
        #expect(video.height == 1080)
        #expect(CompatibilityTable.videoCodec(video.vcodec, ext: video.ext).codec == .h264)
        #expect(video.id == "270", "highest bitrate among the H.264 1080p entries")
        let target = try #require(CompatibilityTable.target(video: video, audio: v.formats.first { $0.id == s.choice.audioID }))
        #expect(target.mode == .merge(.mp4))
    }

    @Test("ZDF: sign-language version only when there is nothing else")
    func zdfSignLanguageLast() throws {
        let v = try Fixture.video("zdf_mediathek")
        #expect(v.formats.contains { $0.isSignLanguage })
        let s = try #require(selector.suggest(v.formats))
        let chosen = try #require(v.formats.first { $0.id == s.choice.videoID })
        #expect(!chosen.isSignLanguage)
        #expect(chosen.height == 1080)
        #expect(chosen.kind == .combined)
        let onlyDGS = v.formats.filter(\.isSignLanguage)
        #expect(selector.bestVideo(onlyDGS)?.isSignLanguage == true)
    }

    @Test("ARD: \"H.264\" is recognized, combined format, MP4 without remux")
    func ardCombined() throws {
        let v = try Fixture.video("ard_mediathek")
        let http = try #require(v.formats.first { $0.id == "http-main-3" })
        #expect(http.kind == .combined)
        #expect(CompatibilityTable.videoCodec(http.vcodec, ext: http.ext) .codec == .h264)
        #expect(CompatibilityTable.videoCodec(http.vcodec, ext: http.ext).known)
        let s = try #require(selector.suggest(v.formats))
        #expect(s.choice.isCombined)
        let chosen = try #require(v.formats.first { $0.id == s.choice.videoID })
        #expect(chosen.height == 1080)
        let t = try #require(CompatibilityTable.target(video: chosen, audio: nil))
        #expect(t.compatible)
        #expect(t.mode == .keep)
        #expect(!s.autoStart)
    }

    @Test("Vimeo: audio track without codec counts as AAC by its extension → MP4")
    func vimeoUnknownAudio() throws {
        let v = try Fixture.video("vimeo")
        let s = try #require(selector.suggest(v.formats))
        let video = try #require(v.formats.first { $0.id == s.choice.videoID })
        let audio = try #require(v.formats.first { $0.id == s.choice.audioID })
        #expect(video.height == 720)
        #expect(audio.note?.contains("high") == true)
        let t = try #require(CompatibilityTable.target(video: video, audio: audio))
        #expect(t.mode == .merge(.mp4))
    }

    @Test("one format → no sheet")
    func singleFormatAutoStart() throws {
        let v = try Fixture.video("generic_single")
        #expect(v.formats.count == 1)
        let s = try #require(selector.suggest(v.formats))
        #expect(s.autoStart)
        #expect(s.choice.isCombined)
        let t = try #require(CompatibilityTable.target(video: v.formats[0], audio: nil))
        #expect(t.mode == .keep)
    }

    @Test("Storyboards are dropped")
    func storyboardsDropped() throws {
        let v = try Fixture.video("yt_multilang_dubs")
        #expect(!v.formats.contains { $0.ext == "mhtml" })
    }
}

@Suite("FormatSelector rules")
struct RuleSelectorTests {
    let selector = FormatSelector()

    @Test("higher-resolution AV1 beats H.264")
    func av1HigherResolution() {
        let f = [fmt("h", .video, v: "avc1.640028", w: 1920, h: 1080, fps: 30, vbr: 5000),
                 fmt("a", .video, v: "av01.0.12M.08", w: 3840, h: 2160, fps: 30, vbr: 3000)]
        #expect(selector.bestVideo(f)?.id == "a")
    }

    @Test("portrait 1080×1920 beats 1280×720")
    func portrait() {
        let f = [fmt("land", .video, v: "avc1", w: 1280, h: 720, fps: 30),
                 fmt("port", .video, v: "avc1", w: 1080, h: 1920, fps: 30)]
        #expect(selector.bestVideo(f)?.id == "port")
    }

    @Test("higher fps wins at the same resolution")
    func fps() {
        let f = [fmt("30", .video, v: "avc1", w: 1920, h: 1080, fps: 30, vbr: 9000),
                 fmt("60", .video, v: "vp9", ext: "webm", w: 1920, h: 1080, fps: 60, vbr: 1000)]
        #expect(selector.bestVideo(f)?.id == "60")
    }

    @Test("HEVC before AV1 at the same resolution, bitrate only within a codec")
    func codecRank() {
        let f = [fmt("av1", .video, v: "av01", w: 1920, h: 1080, fps: 30, vbr: 9000),
                 fmt("hevc", .video, v: "hvc1", w: 1920, h: 1080, fps: 30, vbr: 1000),
                 fmt("hevc2", .video, v: "hev1", w: 1920, h: 1080, fps: 30, vbr: 2000)]
        #expect(selector.bestVideo(f)?.id == "hevc2")
    }

    @Test("AAC 128k beats Opus 160k (≥ 75 %), AAC 96k loses", arguments: [true, false])
    func aacThreshold(withVideo: Bool) {
        let video: Format? = withVideo ? fmt("v", .video, v: "avc1", w: 1920, h: 1080) : nil
        let a128 = fmt("aac128", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "en")
        let a96 = fmt("aac96", .audio, a: "mp4a.40.2", ext: "m4a", abr: 96, lang: "en")
        let opus = fmt("opus160", .audio, a: "opus", ext: "webm", abr: 160, lang: "en")
        #expect(selector.bestAudio([a128, opus], video: video)?.id == "aac128")
        #expect(selector.bestAudio([a96, opus], video: video)?.id == "opus160")
    }

    @Test("incompatible video: higher bitrate wins")
    func incompatibleVideoTakesHigherBitrate() {
        let video = fmt("v", .video, v: "vp9", ext: "webm", w: 1920, h: 1080)
        let a128 = fmt("aac128", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        let opus = fmt("opus160", .audio, a: "opus", ext: "webm", abr: 160)
        #expect(selector.bestAudio([a128, opus], video: video)?.id == "opus160")
    }

    @Test("original ambiguous (equal language_preference) → English")
    func ambiguousOriginal() {
        let fr = fmt("fr", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "fr", pref: 5)
        let en = fmt("en", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "en", pref: 5)
        #expect(selector.bestAudio([fr, en], video: nil)?.id == "en")
    }

    @Test("original unambiguous by language_preference")
    func uniqueOriginalByPreference() {
        let fr = fmt("fr", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "fr", pref: 10)
        let en = fmt("en", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "en", pref: -1)
        #expect(selector.bestAudio([fr, en], video: nil)?.id == "fr")
    }

    @Test("de-AT counts as German")
    func austrianGerman() {
        let at = fmt("at", .audio, a: "mp4a.40.2", ext: "m4a", abr: 64, lang: "de-AT")
        let en = fmt("en", .audio, a: "mp4a.40.2", ext: "m4a", abr: 256, lang: "en", note: "English original")
        #expect(selector.bestAudio([at, en], video: nil)?.id == "at")
        #expect(FormatSelector.primaryLanguage("deu") == "de")
        #expect(FormatSelector.primaryLanguage("de_AT") == "de")
    }

    @Test("audio description last, even behind auto-dubs")
    func descriptiveLast() {
        let desc = fmt("desc", .audio, a: "mp4a.40.2", ext: "m4a", abr: 256, lang: "de", note: "German descriptive")
        let auto = fmt("auto", .audio, a: "mp4a.40.2", ext: "m4a", abr: 64, lang: "es", note: "Español - dubbed-auto")
        #expect(selector.bestAudio([desc, auto], video: nil)?.id == "auto")
    }

    @Test("non-DRC before DRC on a tie")
    func drc() {
        let drc = fmt("140-drc", .audio, a: "mp4a.40.2", ext: "m4a", abr: 129, lang: "en")
        let plain = fmt("140", .audio, a: "mp4a.40.2", ext: "m4a", abr: 129, lang: "en")
        #expect(selector.bestAudio([drc, plain], video: nil)?.id == "140")
    }

    @Test("language order is configurable")
    func customOrder() {
        let s = FormatSelector(languageOrder: [.language("en"), .language("de")])
        let de = fmt("de", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "de")
        let en = fmt("en", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "en")
        #expect(s.bestAudio([de, en], video: nil)?.id == "en")
    }

    @Test("one video + one audio → no sheet; more → sheet")
    func autoStartRules() {
        let v = fmt("v", .video, v: "avc1", w: 1280, h: 720)
        let a = fmt("a", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        let a2 = fmt("a2", .audio, a: "opus", ext: "webm", abr: 160)
        #expect(selector.suggest([v, a])?.autoStart == true)
        #expect(selector.suggest([v, a, a2])?.autoStart == false)
    }

    @Test("audio formats only → suggestion without video")
    func audioOnlySite() {
        let a = fmt("a", .audio, a: "mp3", ext: "mp3", abr: 128)
        let s = selector.suggest([a])
        #expect(s?.choice.videoID == nil)
        #expect(s?.choice.audioID == "a")
        #expect(s?.autoStart == true)
    }

    @Test("video without audio formats: combined format instead of silent video")
    func noAudioFormatsPreferCombined() {
        let v = fmt("v", .video, v: "avc1", w: 1920, h: 1080)
        let k = fmt("k", .combined, v: "avc1", a: "mp4a.40.2", w: 1280, h: 720)
        #expect(selector.suggest([v, k])?.choice == .combined("k"))
    }

    @Test("retry: missing format IDs → choose again")
    func revalidate() {
        let v = fmt("v", .video, v: "avc1", w: 1280, h: 720)
        let a = fmt("a", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)
        let keep = FormatChoice(videoID: "v", audioID: "a")
        #expect(selector.revalidate(keep, against: [v, a]) == keep)
        #expect(selector.revalidate(FormatChoice(videoID: "gone", audioID: "a"), against: [v, a]) == keep)
    }
}

@Suite("FormatSelector mode best MP4")
struct MP4SelectorTests {
    let selector = FormatSelector()

    @Test("best H.264 instead of higher-resolution AV1/VP9, AAC instead of better Opus")
    func h264AndAAC() {
        let f = [fmt("h720", .video, v: "avc1", w: 1280, h: 720, fps: 30, vbr: 2000),
                 fmt("h1080", .video, v: "avc1", w: 1920, h: 1080, fps: 30, vbr: 4000),
                 fmt("av1", .video, v: "av01", w: 3840, h: 2160, fps: 30, vbr: 9000),
                 fmt("vp9", .video, v: "vp9", ext: "webm", w: 2560, h: 1440, fps: 60, vbr: 8000),
                 fmt("aac", .audio, a: "mp4a.40.2", ext: "m4a", abr: 96, lang: "en"),
                 fmt("opus", .audio, a: "opus", ext: "webm", abr: 160, lang: "en")]
        #expect(selector.suggest(f)?.choice == FormatChoice(videoID: "av1", audioID: "opus"))
        let mp4 = selector.suggest(f, mode: .bestMP4)?.choice
        #expect(mp4 == FormatChoice(videoID: "h1080", audioID: "aac"))
        #expect(FormatSelector.mp4Shortfall(mp4, in: f) == nil)
        let t = CompatibilityTable.target(video: f[1], audio: f[4])
        #expect(t?.mode == .merge(.mp4))
    }

    @Test("language beats codec: German Opus before English AAC")
    func languageBeatsCodec() {
        let f = [fmt("v", .video, v: "avc1", w: 1920, h: 1080),
                 fmt("de-opus", .audio, a: "opus", ext: "webm", abr: 128, lang: "de"),
                 fmt("en-aac", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128, lang: "en"),
                 fmt("de-aac", .audio, a: "mp4a.40.2", ext: "m4a", abr: 48, lang: "de")]
        #expect(selector.suggest(f, mode: .bestMP4)?.choice.audioID == "de-aac", "AAC within the German tier")
        let noGermanAAC = Array(f.dropLast())
        let c = selector.suggest(noGermanAAC, mode: .bestMP4)?.choice
        #expect(c?.audioID == "de-opus")
        #expect(FormatSelector.mp4Shortfall(c, in: noGermanAAC)?.contains("AAC") == true)
    }

    @Test("no H.264 → best other picture, with note")
    func noH264Fallback() {
        let f = [fmt("vp9", .video, v: "vp9", ext: "webm", w: 1920, h: 1080),
                 fmt("av1", .video, v: "av01", w: 1280, h: 720),
                 fmt("aac", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)]
        let c = selector.suggest(f, mode: .bestMP4)?.choice
        #expect(c == FormatChoice(videoID: "vp9", audioID: "aac"))
        #expect(FormatSelector.mp4Shortfall(c, in: f)?.contains("H.264") == true)
    }

    @Test("combined format counts only with H.264 and AAC")
    func combinedNeedsBoth() {
        let f = [fmt("k-opus", .combined, v: "avc1", a: "opus", w: 1920, h: 1080),
                 fmt("k-aac", .combined, v: "avc1", a: "mp4a.40.2", w: 1280, h: 720)]
        #expect(selector.suggest(f, mode: .bestMP4)?.choice == .combined("k-aac"))
        #expect(selector.suggest(f)?.choice == .combined("k-opus"))
    }

    @Test("retry chooses again in the stored mode")
    func revalidateWithMode() {
        let f = [fmt("h", .video, v: "avc1", w: 1280, h: 720),
                 fmt("a", .video, v: "av01", w: 1920, h: 1080),
                 fmt("aac", .audio, a: "mp4a.40.2", ext: "m4a", abr: 128)]
        let gone = FormatChoice(videoID: "gone", audioID: "aac")
        #expect(selector.revalidate(gone, against: f, mode: .bestMP4)?.videoID == "h")
        #expect(selector.revalidate(gone, against: f)?.videoID == "a")
    }

    @Test("older masters without mp4Suggestion: fall back to the normal suggestion; mode in the start request")
    func compatibility() throws {
        // What an older master sends: the same JSON without "mp4Suggestion".
        let current = ProbeResult(kind: .video, url: "u", title: nil, duration: nil, thumbnailURL: nil, formats: [],
                                  suggestion: FormatChoice(videoID: "v", audioID: "a"),
                                  mp4Suggestion: FormatChoice(videoID: "h", audioID: "a"), autoStart: false, playlist: nil)
        var dict = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        #expect(dict.removeValue(forKey: "mp4Suggestion") != nil)
        let old = try JSONSerialization.data(withJSONObject: dict)
        let p = try JSONDecoder().decode(ProbeResult.self, from: old)
        #expect(p.mp4Suggestion == nil)
        #expect(p.suggestion(for: .bestMP4) == FormatChoice(videoID: "v", audioID: "a"))
        let r = StartRequest.from(probe: p, choice: nil, wholePlaylist: true, origin: Origin(kind: .device, name: "x"),
                                  mode: .bestMP4)
        let back = try JSONDecoder().decode(StartRequest.self, from: JSONEncoder().encode(r))
        #expect(back.mode == .bestMP4)
    }
}
