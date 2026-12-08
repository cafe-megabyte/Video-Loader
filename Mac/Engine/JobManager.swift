import Darwin
import Foundation
import Observation
import VideoLoaderKit

/// Owns the job list on the master: queue with a limit, yt-dlp processes in their own groups, persistence,
/// quit/crash recovery, retry (Plan.md, "Mac app").
@Observable
final class JobManager {
    private(set) var jobs: [Job] = []
    /// Increases with every change (snapshot version). Starts at the launch time in ms, so that it keeps rising
    /// across restarts (clients drop snapshots that look older).
    private(set) var version = Int(Date().timeIntervalSince1970 * 1000)

    /// Called after every change (the app distributes snapshots, throttled).
    @ObservationIgnored var onChange: (() -> Void)?
    /// A job finished or failed.
    @ObservationIgnored var onEvent: ((JobEvent) -> Void)?

    private let settings: AppSettings
    private let tools: ToolManager
    private let store: JobStore
    private var prober: Prober { Prober(tools: tools, settings: settings) }

    private struct Running {
        var task: Task<Void, Never>?
        var child: ChildProcess?
        var cancelRequested = false
        var lastError: String?
        var finalFile: String?
    }

    @ObservationIgnored private var running: [UUID: Running] = [:]
    @ObservationIgnored private var stoppingForQuit = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(settings: AppSettings, tools: ToolManager, store: JobStore = JobStore()) {
        self.settings = settings
        self.tools = tools
        self.store = store
        jobs = store.load()
    }

    var activeCount: Int { jobs.filter { $0.state.isActive }.count }
    var runningCount: Int { running.count }
    var hasRunningProcesses: Bool { !running.isEmpty }

    func job(_ id: UUID) -> Job? { jobs.first { $0.id == id } }

    // MARK: - Launch / quit

    /// After a start: end orphaned yt-dlp groups of a crash (only if the process really is our yt-dlp),
    /// then continue running and waiting jobs automatically.
    func resumeAfterLaunch() {
        let toolsPath = Instance.toolsFolder.path
        for i in jobs.indices where jobs[i].state == .downloading || jobs[i].state == .analyzing {
            if let pgid = jobs[i].pgid, pgid > 1, let path = executablePath(of: pgid), path.hasPrefix(toolsPath) {
                killpg(pgid, SIGTERM)
                usleep(500_000)
                if executablePath(of: pgid) != nil { killpg(pgid, SIGKILL) }
            }
            jobs[i].pgid = nil
            jobs[i].state = .waiting
            jobs[i].phase = nil
            jobs[i].speed = nil
            jobs[i].eta = nil
        }
        changed(save: true)
        schedule()
    }

    /// ⌘Q: SIGINT to every group, escalation as for cancel. Jobs stay "Lädt"/"Wartet" in jobs.json and are
    /// continued at the next start.
    func stopAllForQuit() async {
        stoppingForQuit = true
        let children = running.values.compactMap(\.child)
        for r in running.values where r.child == nil {
            r.task?.cancel() // analysis in progress
        }
        children.forEach { $0.signalGroup(SIGINT) }
        for (sig, delay) in [(SIGTERM, 5.0), (SIGKILL, 5.0)] {
            let deadline = Date().addingTimeInterval(delay)
            while Date() < deadline, children.contains(where: { !$0.hasExited }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            children.filter { !$0.hasExited }.forEach { $0.signalGroup(sig) }
        }
        for i in jobs.indices where jobs[i].state == .analyzing { jobs[i].state = .waiting }
        store.save(jobs)
    }

    // MARK: - Commands

    /// New download(s). A whole playlist becomes one job per video in a shared folder.
    @discardableResult
    func add(_ request: StartRequest) throws -> [UUID] {
        let now = Date()
        var new: [Job] = []
        if request.wholePlaylist, let p = request.playlist, !p.entries.isEmpty {
            let folder = try JobFolder.create(base: settings.baseFolder, date: now, url: p.url)
            for (i, e) in p.entries.enumerated() {
                new.append(Job(url: e.url, title: e.title, origin: request.origin, createdAt: now, folder: folder, choice: nil,
                               useAlternativeVersion: request.useAlternativeVersion,
                               playlist: PlaylistPosition(index: i + 1, count: p.entries.count, playlistURL: p.url),
                               mode: request.mode))
            }
        } else {
            let folder = try JobFolder.create(base: settings.baseFolder, date: now, url: request.url)
            let hasFormats = request.choice != nil && !request.formats.isEmpty
            new.append(Job(url: request.url, title: request.title, origin: request.origin, createdAt: now, folder: folder,
                           choice: request.choice, formats: hasFormats ? request.formats : nil,
                           useAlternativeVersion: request.useAlternativeVersion, mode: request.mode))
        }
        jobs.append(contentsOf: new)
        changed(save: true)
        schedule()
        return new.map(\.id)
    }

    func cancel(_ id: UUID) {
        guard let job = job(id), job.state.isActive else { return }
        if var r = running[id] {
            r.cancelRequested = true
            running[id] = r
            if let child = r.child {
                Task { await Self.escalate(child) }
            } else {
                r.task?.cancel()
            }
        } else {
            update(id) {
                $0.state = .cancelled
                $0.phase = nil
                $0.speed = nil
                $0.eta = nil
            }
        }
    }

    /// Same folder, same choice; yt-dlp continues partial files. With another yt-dlp version the job analyses
    /// again and keeps its formats if they still exist (otherwise FormatSelector chooses anew).
    func retry(_ id: UUID, alt: Bool?, choice: FormatChoice? = nil, formats: [Format]? = nil) {
        guard let job = job(id), job.state.canRetry, running[id] == nil else { return }
        update(id) {
            let switchVersion = alt != nil && alt != $0.useAlternativeVersion
            if let alt { $0.useAlternativeVersion = alt }
            if let choice, let formats, !formats.isEmpty {
                $0.choice = choice
                $0.formats = formats
            } else if switchVersion {
                $0.formats = nil // analyse again, `choice` is re-validated
            }
            $0.state = .waiting
            $0.errorMessage = nil
            $0.progress = nil
            $0.phase = nil
            $0.speed = nil
            $0.eta = nil
        }
        schedule()
    }

    /// Removes finished, failed and cancelled entries. Files stay untouched.
    func clear() {
        let before = jobs.count
        jobs.removeAll { $0.state.isDone && running[$0.id] == nil }
        if jobs.count != before { changed(save: true) }
    }

    /// Cancels everything that is active (switching to LAN client).
    func cancelAll() {
        for j in jobs where j.state.isActive { cancel(j.id) }
    }

    // MARK: - Queue

    func schedule() {
        guard !stoppingForQuit, tools.isReady else { return }
        let limit = settings.maxConcurrent
        for job in jobs where job.state == .waiting {
            if limit > 0 && running.count >= limit { break }
            start(job.id)
        }
    }

    private func start(_ id: UUID) {
        guard running[id] == nil else { return }
        running[id] = Running()
        let task = Task { [weak self] in
            await self?.run(id)
            self?.finishRun(id)
        }
        running[id]?.task = task
    }

    private func finishRun(_ id: UUID) {
        running[id] = nil
        changed(save: true)
        schedule()
    }

    private func run(_ id: UUID) async {
        guard let job = job(id) else { return }
        guard let version = tools.version(alternative: job.useAlternativeVersion) else {
            fail(id, job.useAlternativeVersion ? "Die alternative yt-dlp-Version ist nicht eingerichtet." : "yt-dlp ist noch nicht geladen.")
            return
        }
        tools.acquire(version)
        defer { tools.release(version) }
        update(id) { $0.ytdlpVersion = version }

        // Playlist videos and retries with another version analyse first (state "Analysiert").
        if job.choice == nil || (job.formats ?? []).isEmpty {
            update(id) { $0.state = .analyzing; $0.phase = nil; $0.progress = nil }
            do {
                let probe = try await prober.probe(url: job.url, alt: job.useAlternativeVersion)
                if Task.isCancelled || running[id]?.cancelRequested == true { return markCancelled(id) }
                let mode = job.mode ?? .bestQuality
                guard let choice = settings.selector.revalidate(job.choice, against: probe.formats, mode: mode) else {
                    return fail(id, "Keine passenden Formate gefunden.")
                }
                let ids = [choice.videoID, choice.audioID].compactMap { $0 }
                update(id) {
                    $0.choice = choice
                    $0.formats = probe.formats.filter { ids.contains($0.id) }
                    if $0.title == nil { $0.title = probe.title }
                }
            } catch {
                if Task.isCancelled || running[id]?.cancelRequested == true { return markCancelled(id) }
                if stoppingForQuit { return }
                return fail(id, error.localizedDescription)
            }
        }
        guard let current = self.job(id), let choice = current.choice, let formats = current.formats else { return }
        if running[id]?.cancelRequested == true { return markCancelled(id) }

        let builder = CommandBuilder(helpersPath: tools.helpersPath, socketTimeout: settings.socketTimeout)
        let folder = JobFolder.absolute(base: settings.baseFolder, relative: current.folder)
        let args: [String]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            args = try builder.downloadArguments(url: current.url, folder: folder.path, prefix: current.playlist?.filePrefix ?? "",
                                                 choice: choice, formats: formats)
        } catch {
            return fail(id, error.localizedDescription)
        }
        update(id) {
            $0.state = .downloading
            $0.phase = choice.videoID == nil ? .audio : .video
            $0.progress = 0
            $0.errorMessage = nil
        }
        let parser = ProgressParser()
        let child: ChildProcess
        do {
            child = try ChildProcess.spawn(executable: tools.executable(version: version).path, arguments: args,
                                           workingDirectory: folder.path) { [weak self] _, line in
                guard let event = parser.parse(line) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handle(event, for: id) }
                }
            }
        } catch {
            return fail(id, error.localizedDescription)
        }
        running[id]?.child = child
        update(id) { $0.pgid = child.pgid }
        changed(save: true)

        let code = await child.waitForExit()
        update(id) { $0.pgid = nil }
        if stoppingForQuit { return }
        let r = running[id]
        if r?.cancelRequested == true { return markCancelled(id) }
        if code == 0 {
            let path = r?.finalFile
            update(id) {
                $0.state = .finished
                $0.progress = 1
                $0.phase = nil
                $0.speed = nil
                $0.eta = nil
                if let path { $0.file = JobFolder.relative(path, base: self.settings.baseFolder) }
            }
            emit(id)
            if let path {
                // URL as Finder comment on the video file only (in the background, see FinderMetadata).
                let url = current.url
                Task.detached {
                    if let problem = await FinderMetadata.setComment(url, on: path) {
                        NSLog("Video Loader: Finder comment: \(problem)")
                    }
                }
            }
        } else {
            fail(id, r?.lastError ?? "yt-dlp beendet mit Code \(code).")
        }
    }

    private func handle(_ event: ProgressParser.Event, for id: UUID) {
        switch event {
        case let .progress(formatID, fraction, speed, eta, _):
            let choice = job(id)?.choice
            update(id, save: false) {
                $0.phase = ProgressParser.phase(forFormatID: formatID, choice: choice)
                if let fraction { $0.progress = fraction }
                $0.speed = speed
                $0.eta = eta
            }
        case .postprocessor(let name):
            if name == "MoveFiles" { return }
            update(id, save: false) {
                $0.phase = ProgressParser.phase(forPostprocessor: name)
                $0.speed = nil
                $0.eta = nil
            }
        case .file(let path):
            running[id]?.finalFile = path
        case .error(let message):
            running[id]?.lastError = message
        case .warning:
            break
        }
    }

    private func markCancelled(_ id: UUID) {
        update(id) {
            $0.state = .cancelled
            $0.phase = nil
            $0.speed = nil
            $0.eta = nil
        }
    }

    private func fail(_ id: UUID, _ message: String) {
        update(id) {
            $0.state = .failed
            $0.errorMessage = message
            $0.phase = nil
            $0.speed = nil
            $0.eta = nil
        }
        emit(id)
    }

    private func emit(_ id: UUID) {
        guard let j = job(id) else { return }
        onEvent?(JobEvent(jobID: id, title: j.title ?? j.url, state: j.state, message: j.errorMessage, origin: j.origin))
    }

    /// SIGINT, after 5 s SIGTERM, after 5 more SIGKILL – to the whole group, so ffmpeg ends too.
    nonisolated static func escalate(_ child: ChildProcess) async {
        child.signalGroup(SIGINT)
        for sig in [SIGTERM, SIGKILL] {
            for _ in 0..<50 {
                if child.hasExited { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
            child.signalGroup(sig)
        }
    }

    // MARK: - Changes

    private func update(_ id: UUID, save: Bool = true, _ change: (inout Job) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[i])
        changed(save: save)
    }

    private func changed(save: Bool) {
        version += 1
        onChange?()
        if save {
            saveTask?.cancel()
            saveTask = nil
            store.save(jobs)
        } else if saveTask == nil {
            saveTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                self.saveTask = nil
                self.store.save(self.jobs)
            }
        }
    }

    /// The master's settings changed (limit): start what may start now.
    func settingsChanged() {
        changed(save: false)
        schedule()
    }
}
