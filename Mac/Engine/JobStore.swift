import Foundation
import VideoLoaderKit

/// The job list on disk: ~/Library/Application Support/Video Loader/jobs.json (Plan.md, "Quit and restart").
struct JobStore {
    let file: URL

    init(file: URL = Instance.current.jobsFile) {
        self.file = file
    }

    func load() -> [Job] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? WireProtocol.makeDecoder().decode([Job].self, from: data)) ?? []
    }

    func save(_ jobs: [Job]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try WireProtocol.makeEncoder().encode(jobs)
            try data.write(to: file, options: .atomic)
        } catch {
            NSLog("Video Loader: jobs.json not written: \(error)")
        }
    }
}
