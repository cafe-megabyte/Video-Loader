import Foundation
import Testing
import VideoLoaderKit

/// Real network run (opt-in: VIDEOLOADER_LIVE_TESTS=1 or the file /tmp/videoloader-live-tests): ToolManager loads
/// yt-dlp_macos.zip from GitHub, JobManager analyses and downloads a short YouTube video with the helpers that
/// Xcode built into the app bundle (VIDEOLOADER_HELPERS or ../Video Loader.app/Contents/Helpers next to the test bundle).
nonisolated enum LiveSwitch {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VIDEOLOADER_LIVE_TESTS"] == "1" || FileManager.default.fileExists(atPath: "/tmp/videoloader-live-tests")
    }
}

@Suite("Live engine", .serialized, .enabled(if: LiveSwitch.enabled))
struct LiveEngineTests {

    static var helpers: URL {
        if let p = ProcessInfo.processInfo.environment["VIDEOLOADER_HELPERS"] { return URL(fileURLWithPath: p) }
        let products = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
        return products.appendingPathComponent("Video Loader.app/Contents/Helpers")
    }

    final class Marker {}

    @Test("Download yt-dlp, analyze, download, merge")
    func liveDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-live-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: "\(Instance.idPrefix).videoloader.mac.LiveTest")
            // removePersistentDomain empties the domain but leaves its plist behind.
            try? FileManager.default.removeItem(at: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(Instance.idPrefix).videoloader.mac.LiveTest.plist"))
        }
        let tools = ToolManager(folder: root.appendingPathComponent("tools"), helpersFolder: Self.helpers)
        let tmp = FileManager.default.temporaryDirectory.path
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: tmp).filter { $0.hasPrefix("videoloader-") && $0.hasSuffix(".zip") })
        await tools.update(force: true)
        let version = try #require(tools.version(alternative: false), "yt-dlp not installed: \(tools.activity)")
        // The downloaded yt-dlp_macos.zip is gone after unpacking (PyInstaller's own _internal/base_library.zip stays).
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: tmp).filter { $0.hasPrefix("videoloader-") && $0.hasSuffix(".zip") })
        #expect(after.subtracting(before).isEmpty, "the ZIP is deleted after unpacking")
        let inTools = try FileManager.default.subpathsOfDirectory(atPath: tools.folder.path).filter { $0.hasSuffix("yt-dlp_macos.zip") }
        #expect(inTools.isEmpty)

        let settings = AppSettings(instance: Instance(suffix: "LiveTest"))
        settings.baseFolder = root.appendingPathComponent("downloads").path
        settings.maxConcurrent = 1
        let jobs = JobManager(settings: settings, tools: tools, store: JobStore(file: root.appendingPathComponent("jobs.json")))

        let url = "https://www.youtube.com/watch?v=yKUui_b7JO0"
        let probe = try await Prober(tools: tools, settings: settings).probe(url: url, alt: false)
        #expect(probe.kind == .video)
        #expect(probe.formats.count > 20, "QuickJS lets YouTube deliver all formats")
        // Small formats for the test: 360p H.264 + AAC → merge to MP4.
        let v = try #require(probe.formats.first { $0.id == "134" })
        let a = try #require(probe.formats.first { $0.id == "139" || $0.id == "140" })
        let choice = FormatChoice(videoID: v.id, audioID: a.id)
        var events: [JobEvent] = []
        jobs.onEvent = { events.append($0) }
        let ids = try jobs.add(StartRequest(url: url, title: probe.title, choice: choice, formats: [v, a], wholePlaylist: false,
                                            playlist: nil, useAlternativeVersion: false, origin: Origin(kind: .mac, name: "Test")))
        let id = try #require(ids.first)
        var phases: Set<Phase> = []
        for _ in 0..<600 {
            if let j = jobs.job(id) {
                if let p = j.phase { phases.insert(p) }
                if j.state.isDone { break }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let job = try #require(jobs.job(id))
        #expect(job.state == .finished, "\(job.errorMessage ?? "")")
        #expect(job.ytdlpVersion == version)
        let file = try #require(job.file)
        #expect(file.hasSuffix(".mp4"))
        #expect(file.hasPrefix("Download  ·  "))
        let path = JobFolder.absolute(base: settings.baseFolder, relative: file).path
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(phases.contains(.video))
        #expect(events.map(\.state) == [.finished])
        // --no-mtime: modification date = download time.
        let mtime = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        #expect(abs(mtime?.timeIntervalSinceNow ?? -9999) < 600)
        let urlFile = JobFolder.absolute(base: settings.baseFolder, relative: job.folder).appendingPathComponent("URL.txt")
        #expect(try String(contentsOf: urlFile, encoding: .utf8) == url)
    }
}
