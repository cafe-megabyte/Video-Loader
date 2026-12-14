import Darwin
import Foundation
import Testing
import VideoLoaderKit

@Suite("Engine")
struct EngineTests {
    @Test("Cancel hits the whole process group (child processes such as ffmpeg too)")
    func processGroupSignal() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-pg-\(UUID().uuidString)")
        // The shell starts a grandchild that writes its pid; SIGINT to the group must end both.
        let script = "sleep 60 & echo $! > '\(marker.path)'; wait"
        let child = try ChildProcess.spawn(executable: "/bin/sh", arguments: ["-c", script]) { _, _ in }
        var grandchild: pid_t = 0
        for _ in 0..<50 {
            if let s = try? String(contentsOf: marker, encoding: .utf8), let p = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                grandchild = p
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(grandchild > 0)
        #expect(getpgid(grandchild) == child.pgid, "the grandchild is in the job's own group")
        #expect(child.pgid != getpgrp(), "not in the app's group")
        await JobManager.escalate(child)
        let code = await child.waitForExit()
        #expect(code != 0)
        try await Task.sleep(for: .milliseconds(200))
        #expect(kill(grandchild, 0) != 0, "grandchild is gone")
        try? FileManager.default.removeItem(at: marker)
    }

    @Test("Lines from stdout and stderr arrive complete")
    func lines() async throws {
        let r = try await ChildProcess.run(executable: "/bin/sh", arguments: ["-c", "echo YTPa; echo YTMMerger >&2; printf 'YTF/x.mp4'"])
        #expect(r.status == 0)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "YTPa\nYTF/x.mp4\n")
        #expect(r.stderr == "YTMMerger")
    }

    @Test("Job folder with timestamp, (2) on collision, URL.txt with hidden extension")
    func jobFolder() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-base-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour, c.minute, c.second) = (2026, 12, 1, 18, 30, 5)
        let date = Calendar.current.date(from: c)!
        let a = try JobFolder.create(base: base, date: date, url: "https://example.com/a")
        let b = try JobFolder.create(base: base, date: date, url: "https://example.com/b")
        #expect(a == "Download  ·  2026-12-01  ·  18-30-05")
        #expect(b == "Download  ·  2026-12-01  ·  18-30-05 (2)")
        let url = URL(fileURLWithPath: base).appendingPathComponent(a).appendingPathComponent("URL.txt")
        #expect(try String(contentsOf: url, encoding: .utf8) == "https://example.com/a")
        #expect(try url.resourceValues(forKeys: [.hasHiddenExtensionKey]).hasHiddenExtension == true)
        #expect(JobFolder.relative(base + "/" + a + "/x.mp4", base: base) == a + "/x.mp4")
    }

    @Test("Instance B has its own defaults, data folder, keychain service and base folder; tools are shared")
    func instance() {
        let a = Instance(arguments: ["app"])
        let b = Instance(arguments: ["app", "-instance", "B"])
        #expect(a.isDefault)
        #expect(b.suffix == "B")
        #expect(a.dataFolder != b.dataFolder)
        #expect(a.keychainService != b.keychainService)
        #expect(a.defaultBaseFolder != b.defaultBaseFolder)
        #expect(b.defaultsSuiteName != nil)
        #expect(b.dataFolder.lastPathComponent == "Video Loader-B")
        #expect(Instance.toolsFolder.path.hasSuffix("Video Loader/tools"))
    }

    @Test("LAN client: yt-dlp is removed (a running version afterwards), alternative remembered for later, nothing downloaded")
    @MainActor
    func toolsRemovedForClient() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for v in ["2026.11.23", "2025.10.01", "2026.11.01"] {
            let dir = root.appendingPathComponent("yt-dlp/\(v)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let exe = dir.appendingPathComponent("yt-dlp_macos")
            try Data("#!/bin/sh\n".utf8).write(to: exe)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        }
        let state = #"{"main": "2026.11.23", "alternative": "2025.10.01", "lastCheck": 0}"#
        try Data(state.utf8).write(to: root.appendingPathComponent("state.json"))

        let tools = ToolManager(folder: root, helpersFolder: root)
        #expect(tools.isReady)
        tools.acquire("2026.11.01") // a job that is still ending
        tools.removeForClientRole()
        #expect(!tools.isReady)
        #expect(tools.state.main == nil && tools.state.alternative == nil && tools.state.lastCheck == nil)
        #expect(tools.state.restoreAlternative == "2025.10.01")
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("yt-dlp").path) == ["2026.11.01"])
        tools.release("2026.11.01")
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("yt-dlp").path).isEmpty)
        // As a client nothing is loaded (no network access here).
        await tools.update(force: true)
        #expect(tools.activity == .idle && tools.state.main == nil)
        // The state survives a restart: the alternative is loaded again when this Mac is master again.
        #expect(ToolManager(folder: root, helpersFolder: root).state.restoreAlternative == "2025.10.01")
    }

    @Test("LAN client at launch: yt-dlp leftovers (version, half-unpacked folder) are deleted, nothing else")
    @MainActor
    func toolsRemovedAtClientLaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        // Nothing there: nothing to do.
        #expect(!ToolManager(folder: root, helpersFolder: root).hasLocalYtdlp)
        // Left over: the state was already cleared as a client, but a version finished unpacking after that and an
        // update was cut off when the app quit.
        try fm.createDirectory(at: root.appendingPathComponent("yt-dlp/2026.12.01"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("yt-dlp/2026.12.01/yt-dlp_macos"))
        try fm.createDirectory(at: root.appendingPathComponent("yt-dlp/.2026.12.02-\(UUID().uuidString)"), withIntermediateDirectories: true)
        try Data(#"{"restoreAlternative": "2025.10.01"}"#.utf8).write(to: root.appendingPathComponent("state.json"))
        let tools = ToolManager(folder: root, helpersFolder: root)
        #expect(tools.hasLocalYtdlp)
        tools.removeForClientRole(atLaunch: true)
        #expect(!tools.hasLocalYtdlp)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("yt-dlp").path))
        #expect(tools.suspended)
        #expect(ToolManager(folder: root, helpersFolder: root).state.restoreAlternative == "2025.10.01")
        // A version in the state alone also counts (folder deleted by hand).
        try Data(#"{"main": "2026.12.01"}"#.utf8).write(to: root.appendingPathComponent("state.json"))
        #expect(ToolManager(folder: root, helpersFolder: root).hasLocalYtdlp)
    }

    @Test("Pairing key from code and clientID")
    func pairingKey() {
        let k1 = LANService.pairingKey(code: "123456", clientID: "A")
        #expect(k1.count == 32)
        #expect(k1 == LANService.pairingKey(code: "123456", clientID: "A"))
        #expect(k1 != LANService.pairingKey(code: "123457", clientID: "A"))
        #expect(k1 != LANService.pairingKey(code: "123456", clientID: "B"))
        #expect(LANService.sixDigitCode().count == 6)
    }
}
