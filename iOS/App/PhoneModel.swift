import Foundation
import Observation
import VideoLoaderKit

/// State of the iPhone app: set up or not, the job list from the relay (long poll while in the foreground),
/// connection status with the Server-Mac's name.
@Observable
final class PhoneModel {
    var isSetUp = DeviceStore.isSetUp
    var snapshot: Snapshot?
    var agent: RelayClient.AgentInfo?
    var connectionError: String?
    var revoked = false
    /// Code from a scanned QR code (videoloader://pair?c=123456).
    var pendingCode: String?
    var alert: String?
    /// A browser asks to sign in to the web app (videoloader://web-login?c=…): Ja/Nein in the app.
    var webLogin: WebLoginPrompt?

    enum WebLoginPrompt: Identifiable {
        case ask(code: String, login: RelayClient.WebLogin)
        case message(String)

        var id: String {
            switch self {
            case .ask(let code, _): return code
            case .message(let m): return m
            }
        }
    }

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var version = -1

    var jobs: [Job] { snapshot?.jobs ?? [] }

    var statusText: String {
        if revoked { return "Dieses iPhone wurde entfernt." }
        if let e = connectionError { return e }
        guard let a = agent else { return "Kein Server-Mac gekoppelt" }
        if a.online { return "\(a.name) online" }
        return "\(a.name) offline – zuletzt gesehen \(a.lastSeen.formatted(date: .abbreviated, time: .shortened))"
    }

    var macOnline: Bool { agent?.online == true && !revoked }

    // MARK: Set up

    func handle(_ url: URL) {
        guard url.scheme == "videoloader",
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "c" })?.value
        else { return }
        switch url.host {
        case "pair": pendingCode = c
        case "web-login": loadWebLogin(code: c)
        default: break
        }
    }

    // MARK: Web app login

    private func loadWebLogin(code: String) {
        guard isSetUp, !revoked else {
            webLogin = .message("Dieses iPhone ist noch nicht eingerichtet. Erst danach kann es Browser anmelden.")
            return
        }
        Task {
            do {
                webLogin = .ask(code: code, login: try await DeviceStore.client.webLogin(code: code))
            } catch {
                webLogin = .message(AnalyzeFlow.message(error))
            }
        }
    }

    func answerWebLogin(code: String, approve: Bool) {
        webLogin = nil
        Task {
            do {
                try await DeviceStore.client.answerWebLogin(code: code, approve: approve)
            } catch {
                webLogin = .message(AnalyzeFlow.message(error))
            }
        }
    }

    func setUp(code: String) async throws {
        let digits = code.filter(\.isNumber)
        let answer = try await RelayClient(baseURL: DeviceStore.baseURL, token: nil)
            .claim(code: digits, deviceID: DeviceStore.deviceID, name: DeviceStore.deviceName)
        DeviceStore.setToken(answer.token)
        DeviceStore.serverMacName = answer.serverMac
        revoked = false
        isSetUp = true
        pendingCode = nil
        AppDelegate.registerForPush()
        start()
    }

    func reset() {
        stop()
        DeviceStore.setToken(nil)
        isSetUp = false
        snapshot = nil
        agent = nil
        revoked = false
        version = -1
    }

    /// Abmelden: ends this iPhone's session on the server, then forgets the token. Without a connection it is
    /// forgotten here anyway; the session then stays in the list until it is ended elsewhere.
    func logout() async {
        stop()
        try? await DeviceStore.client.logout()
        reset()
    }

    func rename(_ name: String) {
        DeviceStore.deviceName = name
        Task { try? await DeviceStore.client.rename(name) }
    }

    // MARK: Long poll (foreground only)

    func start() {
        guard isSetUp, pollTask == nil else { return }
        pollTask = Task { [weak self] in await self?.poll() }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        version = -1
        await fetch(wait: 0)
    }

    private func poll() async {
        var backoff = 1.0
        while !Task.isCancelled, isSetUp {
            if await fetch(wait: DeviceStore.longPollSeconds) {
                backoff = 1
            } else {
                if revoked { return }
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(30, backoff * 2)
            }
        }
    }

    @discardableResult
    private func fetch(wait: Int) async -> Bool {
        do {
            let s = try await DeviceStore.client.state(since: version, wait: wait)
            agent = s.agent
            connectionError = nil
            if s.unchanged != true {
                version = s.version
                if let snap = s.snapshot {
                    if snap.v != WireProtocol.version {
                        connectionError = WireProtocol.updateMessage
                    } else {
                        snapshot = snap
                    }
                } else {
                    snapshot = nil
                }
            }
            return true
        } catch RelayClient.RelayError.deviceRevoked {
            revoked = true
            return false
        } catch is CancellationError {
            return false
        } catch {
            if !Task.isCancelled { connectionError = AnalyzeFlow.message(error) }
            return false
        }
    }

    // MARK: Commands

    func cancel(_ job: Job) { run { try await DeviceStore.client.cancel(jobID: job.id) } }
    func clear() { run { try await DeviceStore.client.clear() } }

    func retry(_ job: Job, alternative: Bool? = nil, sheet: @escaping (ProbeResult) -> Void) {
        let alt = alternative ?? job.useAlternativeVersion
        guard alt != job.useAlternativeVersion, let choice = job.choice else {
            run { try await DeviceStore.client.retry(jobID: job.id, alt: alt) }
            return
        }
        // Other version: if the stored formats are missing and there is no single sensible combination, the
        // sheet appears here, at the trigger.
        Task {
            do {
                let p = try await DeviceStore.client.probe(url: job.url, alt: alt)
                let ids = Set(p.formats.map(\.id))
                if [choice.videoID, choice.audioID].compactMap({ $0 }).allSatisfy(ids.contains) {
                    try await DeviceStore.client.retry(jobID: job.id, alt: alt)
                } else if p.autoStart, let s = p.suggestion {
                    try await DeviceStore.client.retry(jobID: job.id, alt: alt, choice: s,
                                                       formats: p.formats.filter { [s.videoID, s.audioID].contains($0.id) })
                } else {
                    sheet(p)
                }
            } catch {
                alert = AnalyzeFlow.message(error)
            }
        }
    }

    private func run(_ op: @escaping () async throws -> Void) {
        Task {
            do { try await op() } catch { alert = AnalyzeFlow.message(error) }
        }
    }
}
