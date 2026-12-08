import AppKit
import Foundation
import NetFS

/// "Im Finder zeigen" on a client: mount the master's share (smb://…) when needed, then select the file
/// (Plan.md, "Show in Finder on a LAN client"). Credentials come from the system dialog or the keychain.
///
/// An existing mount is reused even when it was made under another host name (Finder sidebar mounts use the
/// Bonjour name, e.g. `smb://Mac-mini._smb._tcp.local/yt-dlp`), with another user, or when the share URL
/// points into a subfolder of the mounted share.
enum ShareMount {
    enum MountError: Error, LocalizedError {
        case badURL
        case failed(Int32)
        case notFound(tried: String)

        var errorDescription: String? {
            switch self {
            case .badURL: return "Die Freigabe-URL ist ungültig."
            case .failed(let c): return "Die Freigabe ließ sich nicht verbinden (Fehler \(c))."
            case .notFound(let tried):
                return "Die Datei wurde in der Freigabe nicht gefunden. Gesucht unter:\n\(tried)\n\n"
                    + "Die Freigabe-URL muss auf den Basisordner des Masters zeigen oder auf einen Ordner darüber."
            }
        }
    }

    /// `baseFolder` is the master's base folder; it lets the share point to a parent of it (e.g. the home folder).
    static func reveal(shareURL: String, baseFolder: String, relativePath: String) async throws {
        guard let url = parse(shareURL) else { throw MountError.badURL }
        let mountPoint = try await mount(url, probe: relativePath)
        guard let file = locate(relativePath, in: mountPoint, baseFolder: baseFolder) else {
            throw MountError.notFound(tried: mountPoint.appendingPathComponent(relativePath).path)
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    /// Finds the file below the mounted folder. Tries the folder itself, then the tails of the master's base folder
    /// (`yt-dlp/…`, `TMP/yt-dlp/…`, …) in case the share is a parent of it, each in both Unicode normal forms.
    /// Falls back to the job folder when the file itself is gone.
    static func locate(_ relativePath: String, in folder: URL, baseFolder: String) -> URL? {
        let fm = FileManager.default
        let baseParts = (baseFolder as NSString).standardizingPath.split(separator: "/").map(String.init)
        var prefixes: [[String]] = [[]]
        for n in stride(from: 1, through: baseParts.count, by: 1) { prefixes.append(Array(baseParts.suffix(n))) }
        let relVariants = Array(Set([relativePath, relativePath.precomposedStringWithCanonicalMapping,
                                     relativePath.decomposedStringWithCanonicalMapping]))
        func candidate(_ prefix: [String], _ rel: String) -> URL {
            folder.appendingPathComponent((prefix + [rel]).joined(separator: "/"))
        }
        for prefix in prefixes {
            for rel in relVariants where fm.fileExists(atPath: candidate(prefix, rel).path) { return candidate(prefix, rel) }
        }
        // The file may have been renamed or deleted on the master: show its job folder instead.
        let jobFolder = (relativePath as NSString).deletingLastPathComponent
        guard !jobFolder.isEmpty else { return nil }
        for prefix in prefixes {
            for rel in Set([jobFolder, jobFolder.precomposedStringWithCanonicalMapping, jobFolder.decomposedStringWithCanonicalMapping])
            where fm.fileExists(atPath: candidate(prefix, rel).path) { return candidate(prefix, rel) }
        }
        return nil
    }

    /// Mounts (or finds an existing mount) and returns the folder the share URL points to.
    /// `probe` is a path relative to that folder; it lets a mount under another host name count as a match.
    static func mount(_ url: URL, probe: String? = nil) async throws -> URL {
        // 1. Same host and share (ignoring user, case, encoding, ".local"/Bonjour suffixes).
        if let existing = existingMount(for: url, matchHost: true) { return existing }
        // 2. Same share name on another host alias (IP, Bonjour name …), confirmed by the file being there.
        if let probe, let existing = existingMount(for: url, matchHost: false, probe: probe) { return existing }
        do {
            return try await netFSMount(url)
        } catch MountError.failed(let code) where code == EEXIST {
            // macOS says the share is already mounted, just under a URL we did not recognize.
            if let existing = existingMount(for: url, matchHost: false) { return existing }
            throw MountError.failed(code)
        }
    }

    private static func netFSMount(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { c in
            var requestID: AsyncRequestID?
            let open = NSMutableDictionary()
            open[kNAUIOptionKey] = kNAUIOptionAllowUI
            let rc = NetFSMountURLAsync(url as CFURL, nil, nil, nil, open, nil, &requestID, DispatchQueue.main) { status, _, mountpoints in
                if status == 0, let points = mountpoints as? [String], let first = points.first {
                    c.resume(returning: URL(fileURLWithPath: first))
                } else {
                    c.resume(throwing: MountError.failed(status))
                }
            }
            if rc != 0 { c.resume(throwing: MountError.failed(rc)) }
        }
    }

    // MARK: Matching

    /// Accepts the URL as typed, including spaces or umlauts in the share name.
    static func parse(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: t), u.scheme != nil, u.host != nil { return u }
        if let enc = t.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
           let u = URL(string: enc), u.scheme != nil, u.host != nil { return u }
        return nil
    }

    private static func existingMount(for url: URL, matchHost: Bool, probe: String? = nil) -> URL? {
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        let want = Key(url)
        var best: (url: URL, depth: Int)?
        for v in volumes {
            guard let remount = (try? v.resourceValues(forKeys: Set(keys)))?.volumeURLForRemounting else { continue }
            let have = Key(remount)
            guard have.scheme == want.scheme, !have.path.isEmpty,
                  have.path.count <= want.path.count, Array(want.path.prefix(have.path.count)) == have.path else { continue }
            if matchHost, have.host != want.host { continue }
            // The share URL may point into a subfolder of the mounted share.
            let folder = want.originalPath.dropFirst(have.path.count).reduce(v) { $0.appendingPathComponent($1) }
            if let probe, !FileManager.default.fileExists(atPath: folder.appendingPathComponent(probe).path) { continue }
            if best == nil || have.path.count > best!.depth { best = (folder, have.path.count) }
        }
        return best?.url
    }

    /// Comparable form of a share URL: scheme, host without `.local`/Bonjour suffix, decoded lowercased path.
    struct Key: Equatable {
        let scheme: String
        let host: String
        let path: [String]
        let originalPath: [String]

        init(_ url: URL) {
            scheme = (url.scheme ?? "").lowercased()
            var h = (url.host(percentEncoded: false) ?? "").lowercased()
            while h.hasSuffix(".") { h.removeLast() }
            for suffix in ["._smb._tcp.local", "._afpovertcp._tcp.local", "._nfs._tcp.local", ".local"] where h.hasSuffix(suffix) {
                h.removeLast(suffix.count)
                break
            }
            // Bonjour names keep spaces ("Mac mini"), DNS names use dashes ("mac-mini").
            host = h.replacingOccurrences(of: " ", with: "-")
            originalPath = url.path(percentEncoded: false).split(separator: "/").map(String.init)
            path = originalPath.map { $0.lowercased() }
        }
    }
}
