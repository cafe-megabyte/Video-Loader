import AppKit
import Foundation
import Observation
import ServiceManagement
import VideoLoaderKit

/// Glue of the Mac app: role (master / LAN client), job list for the UI, commands, distribution of snapshots
/// to LAN clients and the relay.
@Observable
final class AppModel {
    let settings: AppSettings
    let tools: ToolManager
    let jobs: JobManager
    let lanMaster: LANMaster
    let lanClient: LANClient
    let relay: RelayAgent

    /// URL field focus request (⌘L, cold start).
    var focusURLField = 0
    /// Sheet in the main window.
    var sheet: SheetRequest?
    /// Analysis running for the URL field.
    var analyzing = false
    var alert: AlertMessage?

    struct SheetRequest: Identifiable {
        let id = UUID()
        var probe: ProbeResult
        /// Retry with the other yt-dlp version whose stored formats are missing.
        var retryJobID: UUID?
    }

    struct AlertMessage: Identifiable {
        let id = UUID()
        var title: String
        var message: String
    }

    @ObservationIgnored private var distributeTask: Task<Void, Never>?
    @ObservationIgnored private var lastDistribution = Date.distantPast
    @ObservationIgnored private var activity: NSObjectProtocol?

    init() {
        let settings = AppSettings()
        let tools = ToolManager()
        self.settings = settings
        self.tools = tools
        jobs = JobManager(settings: settings, tools: tools)
        lanMaster = LANMaster(settings: settings)
        lanClient = LANClient(settings: settings)
        relay = RelayAgent(settings: settings)

        jobs.onChange = { [weak self] in self?.jobsChanged() }
        jobs.onEvent = { [weak self] e in self?.jobEvent(e) }
        lanMaster.commandHandler = { [weak self] cmd, _ in await self?.execute(cmd) ?? .failure("—") }
        lanMaster.snapshotProvider = { [weak self] in self?.snapshot() ?? Snapshot(version: 0, masterID: "", masterName: "", jobs: [], settings: settings.masterSettings, tools: ToolVersions()) }
        lanClient.onEvent = { e in Notifier.post(e) }
        lanClient.onUnpaired = { [weak self] in self?.becameMaster() }
        lanClient.onPaired = { [weak self] in self?.removeLocalTools() }
        relay.commandHandler = { [weak self] cmd in await self?.execute(cmd) ?? .failure("—") }
        relay.snapshotProvider = { [weak self] in self?.snapshot() ?? Snapshot(version: 0, masterID: "", masterName: "", jobs: [], settings: settings.masterSettings, tools: ToolVersions()) }
        relay.isBusy = { [weak self] in self?.jobs.hasRunningProcesses ?? false }
    }

    func launch() {
        Notifier.requestAuthorization()
        lanClient.startBrowsing()
        if isClient {
            // Every start as a client: delete yt-dlp if anything is left (paired before this rule, the removal was
            // skipped because a second instance ran, or an update was cut off when the app quit).
            if tools.hasLocalYtdlp { removeLocalTools(atLaunch: true) }
            lanClient.connect()
        } else {
            startMaster()
        }
        updateActivity()
    }

    private func startMaster() {
        tools.start()
        jobs.resumeAfterLaunch()
        lanMaster.start()
        relay.start()
        // When yt-dlp arrives (first start), waiting jobs can begin.
        Task { [weak self] in
            while let self, !self.tools.isReady { try? await Task.sleep(for: .seconds(2)) }
            self?.jobs.schedule()
            self?.distribute()
        }
    }

    // MARK: Role

    var isClient: Bool { lanClient.isPaired }

    /// Jobs shown in the list (identical on master and client).
    var visibleJobs: [Job] { isClient ? (lanClient.snapshot?.jobs ?? []) : jobs.jobs }

    var masterSettings: MasterSettings { isClient ? (lanClient.snapshot?.settings ?? settings.masterSettings) : settings.masterSettings }
    var toolVersions: ToolVersions { isClient ? (lanClient.snapshot?.tools ?? ToolVersions()) : tools.versions }
    var hasAlternativeVersion: Bool { toolVersions.alternative != nil }

    /// Client without connection: list greyed out, input blocked.
    var inputBlocked: Bool { isClient && lanClient.status != .connected }

    var roleText: String {
        if isClient {
            let name = lanClient.pairing?.masterName ?? "Mac"
            switch lanClient.status {
            case .connected: return "Verbunden mit \(name)"
            case .failed(let m): return "\(name): \(m)"
            default: return "Verbindung zu \(name) getrennt – verbinde neu…"
            }
        }
        return "Master"
    }

    /// Relay pairing (iPhone access) only exists on the master; a LAN client is unpaired by design, so nil there.
    var serverText: String? {
        if isClient { return nil }
        switch relay.status {
        case .paired:
            if relay.baseURL == nil { return "Server-Mac (Server-URL fehlt)" }
            return relay.online ? "Server-Mac" : "Server-Mac (Server nicht erreichbar)"
        case .unpaired: return relay.baseURL == nil ? nil : "Nicht gekoppelt" // no server set: works on its own
        case let .replaced(by, at): return "Abgelöst durch \(by) am \(at.formatted(date: .abbreviated, time: .shortened))"
        }
    }

    /// Before pairing as a client: jobs to cancel (for the dialog).
    var activeJobCount: Int { jobs.activeCount }

    /// Switch to LAN client: cancel own jobs, leave the server, stop master services.
    func prepareForClientRole() async {
        jobs.cancelAll()
        if relay.isPaired { await relay.unpair() }
        lanMaster.stop()
        tools.stop()
    }

    /// A LAN client needs no yt-dlp: the master runs every analysis and download. The tools folder is shared by all
    /// instances, so only the normal instance removes it, and only while no other instance (LAN test) is running.
    /// After "Trennen", `startMaster()` loads the current version again.
    private func removeLocalTools(atLaunch: Bool = false) {
        guard Instance.current.isDefault else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard others.isEmpty else { return }
        tools.removeForClientRole(atLaunch: atLaunch)
    }

    /// After "Trennen" (or when the master removed us): master again, but NOT Server-Mac.
    func becameMaster() {
        startMaster()
        distribute()
    }

    func disconnectFromMaster() {
        lanClient.disconnect()
        becameMaster()
    }

    // MARK: Commands (local on the master, via LAN on a client)

    var origin: Origin { Origin(kind: .mac, name: settings.instance.macName) }

    func probe(_ url: String, alt: Bool) async throws -> ProbeResult {
        let r = await execute(.probe(url, alt: alt))
        if let p = r.probe { return p }
        throw NSError(domain: "VideoLoader", code: 1, userInfo: [NSLocalizedDescriptionKey: r.error ?? "Analyse fehlgeschlagen."])
    }

    func execute(_ command: Command) async -> CommandResult {
        if isClient {
            return await lanClient.send(command, timeout: command.kind == .probe ? .seconds(200) : .seconds(30))
        }
        switch command.kind {
        case .probe:
            guard let url = command.url else { return .failure("URL fehlt.") }
            do {
                let p = try await Prober(tools: tools, settings: settings).probe(url: url, alt: command.alt ?? false)
                return CommandResult(ok: true, probe: p)
            } catch {
                return .failure(error.localizedDescription)
            }
        case .start:
            guard let r = command.start else { return .failure("Auftrag fehlt.") }
            do {
                try jobs.add(r)
                return .success
            } catch {
                return .failure(error.localizedDescription)
            }
        case .cancel:
            if let id = command.jobID { jobs.cancel(id) }
            return .success
        case .retry:
            if let id = command.jobID { jobs.retry(id, alt: command.alt, choice: command.choice, formats: command.formats) }
            return .success
        case .clear:
            jobs.clear()
            return .success
        }
    }

    // MARK: URL field

    /// Analysis from the URL field or the clipboard: without a sheet if there is only one sensible combination.
    func analyze(_ raw: String, alt: Bool = false) {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !inputBlocked else { return }
        guard isClient || tools.isReady else {
            alert = AlertMessage(title: "yt-dlp fehlt", message: "yt-dlp wird noch geladen. Bitte gleich noch einmal versuchen.")
            return
        }
        analyzing = true
        Task {
            defer { analyzing = false }
            do {
                let p = try await probe(url, alt: alt)
                if p.autoStart && p.kind == .video, let choice = p.suggestion {
                    await start(StartRequest.from(probe: p, choice: choice, wholePlaylist: false, origin: origin))
                } else {
                    sheet = SheetRequest(probe: p)
                }
            } catch {
                alert = AlertMessage(title: "Analyse fehlgeschlagen", message: error.localizedDescription)
            }
        }
    }

    func start(_ request: StartRequest) async {
        let r = await execute(.start(request))
        if !r.ok { alert = AlertMessage(title: "Download nicht gestartet", message: r.error ?? "") }
    }

    func cancel(_ job: Job) {
        Task { _ = await execute(.cancel(job.id)) }
    }

    func clear() {
        Task { _ = await execute(.clear) }
    }

    func retry(_ job: Job, alternative: Bool? = nil) {
        let alt = alternative ?? job.useAlternativeVersion
        guard alt != job.useAlternativeVersion, let choice = job.choice else {
            Task { _ = await execute(.retry(job.id, alt: alt)) }
            return
        }
        // Other yt-dlp version: analyse first; if the stored formats are missing and there is no single
        // sensible combination, the sheet appears here (at the trigger).
        Task {
            do {
                let p = try await probe(job.url, alt: alt)
                let ids = Set(p.formats.map(\.id))
                if [choice.videoID, choice.audioID].compactMap({ $0 }).allSatisfy(ids.contains) {
                    _ = await execute(.retry(job.id, alt: alt))
                } else if p.autoStart, let s = p.suggestion {
                    _ = await execute(.retry(job.id, alt: alt, choice: s, formats: p.formats.filter { [s.videoID, s.audioID].contains($0.id) }))
                } else {
                    sheet = SheetRequest(probe: p, retryJobID: job.id)
                }
            } catch {
                alert = AlertMessage(title: "Analyse fehlgeschlagen", message: error.localizedDescription)
            }
        }
    }

    func revealInFinder(_ job: Job) {
        guard let file = job.file else { return }
        if isClient {
            guard let share = masterSettings.shareURL else { return }
            Task {
                do { try await ShareMount.reveal(shareURL: share, baseFolder: masterSettings.baseFolder, relativePath: file) } catch {
                    alert = AlertMessage(title: "Freigabe nicht erreichbar", message: error.localizedDescription)
                }
            }
        } else {
            let url = JobFolder.absolute(base: settings.baseFolder, relative: file)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func canReveal(_ job: Job) -> Bool {
        guard job.file != nil else { return false }
        return !isClient || masterSettings.shareURL != nil
    }

    // MARK: Snapshots

    func snapshot() -> Snapshot {
        Snapshot(version: jobs.version, masterID: settings.macID, masterName: settings.instance.macName, jobs: jobs.jobs,
                 settings: settings.masterSettings, tools: tools.versions)
    }

    private func jobsChanged() {
        distribute()
        relay.markStateDirty()
        updateActivity()
    }

    /// LAN clients at most 4× per second.
    func distribute() {
        guard !isClient, distributeTask == nil else { return }
        let wait = max(0, 0.25 - Date().timeIntervalSince(lastDistribution))
        distributeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.distributeTask = nil
            self.lastDistribution = Date()
            self.lanMaster.broadcast(self.snapshot())
        }
    }

    /// Master settings changed: the limit may let jobs start; clients see the new values.
    func masterSettingsChanged() {
        jobs.settingsChanged()
        relay.markStateDirty()
    }

    private func jobEvent(_ e: JobEvent) {
        Notifier.post(e)
        lanMaster.broadcast(e)
        relay.send(e)
    }

    /// No App Nap / idle sleep while downloads run or while this Mac is the Server-Mac.
    func updateActivity() {
        let needed = jobs.hasRunningProcesses || relay.isPaired
        if needed, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Video Loader: Downloads / Server-Mac")
        } else if !needed, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    // MARK: Dock, menu bar, login item

    /// Dock icon, and with it the app's menu bar: always when the setting is on, otherwise while a window is open
    /// (also minimized, so it can be brought back from the Dock).
    func applyDockIcon() {
        setActivationPolicy(settings.showDockIcon || Self.hasOpenWindow ? .regular : .accessory)
    }

    /// Call before a window is brought up: switching to .regular before the window activates shows the menu bar
    /// right away (switching afterwards can leave the previous app's menu bar until the next app switch).
    func willShowWindow() {
        setActivationPolicy(.regular)
    }

    private func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    /// Every window with a title bar counts (main window, Settings, Licenses, About panel); the menu bar extra and
    /// AppKit's helper windows have none.
    private static var hasOpenWindow: Bool {
        NSApp.windows.contains { w in
            (w.isVisible || w.isMiniaturized) && w.styleMask.contains(.titled)
        }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                alert = AlertMessage(title: "Anmeldeobjekt", message: error.localizedDescription)
            }
        }
    }

    // MARK: Quit

    var hasRunningDownloads: Bool { !isClient && jobs.hasRunningProcesses }

    func prepareForQuit() async {
        await jobs.stopAllForQuit()
        lanMaster.stop()
        relay.stop()
    }
}
