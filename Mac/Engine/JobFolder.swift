import Foundation

/// One folder per download (Plan.md, "Per download"):
/// `<Basis>/Download  ·  YYYY-MM-DD  ·  HH-MM-SS`, created when the job is created, with `URL.txt` (hidden extension).
enum JobFolder {
    static func name(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd  ·  HH-mm-ss"
        return "Download  ·  " + f.string(from: date)
    }

    /// Creates the folder (with " (2)", " (3)" … if it exists) and `URL.txt`. Returns the folder name relative to `base`.
    static func create(base: String, date: Date, url: String) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        let stem = name(for: date)
        var candidate = stem
        var n = 2
        while fm.fileExists(atPath: (base as NSString).appendingPathComponent(candidate)) {
            candidate = "\(stem) (\(n))"
            n += 1
        }
        let folder = URL(fileURLWithPath: base).appendingPathComponent(candidate, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try writeURLFile(in: folder, url: url)
        return candidate
    }

    static func writeURLFile(in folder: URL, url: String) throws {
        var file = folder.appendingPathComponent("URL.txt")
        try url.trimmingCharacters(in: .whitespacesAndNewlines).write(to: file, atomically: true, encoding: .utf8)
        var values = URLResourceValues()
        values.hasHiddenExtension = true
        try? file.setResourceValues(values)
    }

    static func absolute(base: String, relative: String) -> URL {
        URL(fileURLWithPath: base).appendingPathComponent(relative)
    }

    /// Path relative to the base folder (for snapshots and the share on clients).
    static func relative(_ path: String, base: String) -> String {
        let b = (base as NSString).standardizingPath + "/"
        let p = (path as NSString).standardizingPath
        return p.hasPrefix(b) ? String(p.dropFirst(b.count)) : p
    }
}

/// URL as Finder comment on the video file, via an Apple Event to the Finder (entitlement
/// com.apple.security.automation.apple-events; macOS asks once "Video Loader möchte Finder steuern").
/// Runs `osascript` as a child process, so that the permission question never blocks the app's main thread;
/// TCC attributes the request to the app (responsible process).
enum FinderMetadata {
    /// nil on success, otherwise the error text.
    nonisolated static func setComment(_ comment: String, on path: String) async -> String? {
        let script = """
        on run argv
            tell application "Finder" to set comment of (POSIX file (item 1 of argv) as alias) to (item 2 of argv)
        end run
        """
        do {
            let r = try await ChildProcess.run(executable: "/usr/bin/osascript", arguments: ["-e", script, path, comment])
            return r.status == 0 ? nil : (r.stderr.isEmpty ? "osascript \(r.status)" : r.stderr)
        } catch {
            return error.localizedDescription
        }
    }
}
