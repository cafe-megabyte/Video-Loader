import Foundation
import Observation
import VideoLoaderKit

/// The Server-Mac side of the relay: pairing with the admin password, long poll for commands, state and
/// events upwards, iPhone codes and device list (Plan.md, "Server-Mac" and "Setting up an iPhone").
@Observable
final class RelayAgent {
    enum Status: Equatable {
        case unpaired
        case paired(since: Date)
        case replaced(by: String, at: Date)
    }

    private(set) var status: Status = .unpaired
    private(set) var online = false
    private(set) var lastError: String?
    private(set) var devices: [AgentAPI.Device] = []
    private(set) var magicLinks: [AgentAPI.MagicLink] = []
    /// Code + QR for "iPhone hinzufügen…".
    private(set) var deviceCode: (code: String, expires: Date)?

    /// Executes a relay command on the master (set by the app). Probe results are returned.
    @ObservationIgnored var commandHandler: ((Command) async -> CommandResult)?
    @ObservationIgnored var snapshotProvider: (() -> Snapshot)?
    /// Whether downloads are running (state goes up every ~2 s then).
    @ObservationIgnored var isBusy: (() -> Bool)?

    /// The relay origin from the settings (typed in by hand), nil when none is set.
    var baseURL: URL? { settings.relayURL }
    private let settings: AppSettings
    private let keychain: Keychain
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var stateDirty = false
    @ObservationIgnored private var lastStatePush = Date.distantPast

    static let tokenAccount = "relay.agentToken"
    static let apnsAccount = "relay.apnsKey"

    init(settings: AppSettings, keychain: Keychain = Keychain()) {
        self.settings = settings
        self.keychain = keychain
        if keychain.string(Self.tokenAccount) != nil {
            status = .paired(since: settings.date("relay.pairedAt") ?? Date())
        } else if let by = settings.string("relay.replacedBy") {
            status = .replaced(by: by, at: settings.date("relay.replacedAt") ?? Date())
        }
    }

    var isPaired: Bool { if case .paired = status { return true } else { return false } }

    /// Requests can only be made with a server URL; callers check `baseURL` (or `isPaired` + `start()`) first.
    private var api: AgentAPI {
        AgentAPI(baseURL: baseURL ?? URL(string: "https://invalid.invalid")!, token: keychain.string(Self.tokenAccount))
    }

    /// Long-poll wait asked for. The relay caps it at its own `longPollSeconds`, so the Mac needs no copy of it.
    static let longPollWait = 50

    // MARK: Pairing

    /// "Als Server-Mac koppeln…": returns the replaced Mac (name, date) if there was one.
    func pair(password: String) async throws -> (name: String, at: Date)? {
        guard let baseURL else { throw AgentAPI.APIError.transport("keine Server-URL eingetragen") }
        let r = try await AgentAPI(baseURL: baseURL, token: nil).claim(password: password, macID: settings.macID, macName: settings.instance.macName)
        keychain.set(r.token, for: Self.tokenAccount)
        if let apns = r.apns, let data = try? JSONEncoder().encode(apns) {
            keychain.set(data, for: Self.apnsAccount)
        }
        settings.set(date: r.pairedAt, "relay.pairedAt")
        settings.set(nil, "relay.replacedBy")
        status = .paired(since: r.pairedAt)
        lastError = nil
        start()
        if let name = r.replacedName { return (name, r.replacedAt ?? Date()) }
        return nil
    }

    /// "Entkoppeln" (also automatically when this Mac becomes a LAN client).
    func unpair() async {
        if isPaired, baseURL != nil { try? await api.unpair() }
        forget()
        status = .unpaired
    }

    private func forget() {
        stop()
        keychain.remove(Self.tokenAccount)
        keychain.remove(Self.apnsAccount)
        settings.set(date: nil, "relay.pairedAt")
        devices = []
        magicLinks = []
        deviceCode = nil
        online = false
    }

    private func handleReplaced(_ error: AgentAPI.APIError) {
        switch error {
        case let .replaced(name, at):
            forget()
            settings.set(name, "relay.replacedBy")
            settings.set(date: at, "relay.replacedAt")
            status = .replaced(by: name, at: at)
            Notifier.post(title: "Server-Mac abgelöst", body: "Abgelöst durch \(name) am \(at.formatted(date: .abbreviated, time: .shortened)).")
        case .unpaired:
            forget()
            status = .unpaired
        default:
            break
        }
    }

    // MARK: Loops

    func start() {
        guard isPaired, baseURL != nil, pollTask == nil else { return }
        pollTask = Task { [weak self] in await self?.pollLoop() }
        markStateDirty()
        Task { await self.refreshDevices() }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        stateTask?.cancel()
        stateTask = nil
    }

    private func pollLoop() async {
        var backoff = 2.0
        while !Task.isCancelled, isPaired, baseURL != nil {
            do {
                let commands = try await api.commands(wait: Self.longPollWait)
                online = true
                lastError = nil
                backoff = 2
                for c in commands { handle(c) }
            } catch let e as AgentAPI.APIError {
                if case .replaced = e { handleReplaced(e); return }
                if case .unpaired = e { handleReplaced(e); return }
                online = false
                lastError = e.localizedDescription
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(60, backoff * 2)
            } catch {
                online = false
                try? await Task.sleep(for: .seconds(backoff))
            }
        }
    }

    private func handle(_ c: AgentAPI.RelayCommand) {
        let api = self.api
        Task { [weak self] in
            guard let self else { return }
            let result: CommandResult
            if c.command.v != WireProtocol.version {
                result = .failure(WireProtocol.updateMessage)
            } else {
                result = await self.commandHandler?(c.command) ?? .failure("Mac nicht bereit.")
            }
            if c.command.kind == .probe {
                do { try await api.probeResult(id: c.id, result: result) } catch let e as AgentAPI.APIError { self.handleReplaced(e) } catch {}
            }
        }
    }

    /// The job list changed. While downloads run, state goes up at most every 2 s, otherwise at once.
    func markStateDirty() {
        guard isPaired, baseURL != nil else { return }
        stateDirty = true
        guard stateTask == nil else { return }
        stateTask = Task { [weak self] in
            guard let self else { return }
            while self.stateDirty, !Task.isCancelled, self.isPaired, self.baseURL != nil {
                let busy = self.isBusy?() ?? false
                let wait = busy ? max(0, 2 - Date().timeIntervalSince(self.lastStatePush)) : 0.3
                try? await Task.sleep(for: .seconds(wait))
                self.stateDirty = false
                guard let snap = self.snapshotProvider?() else { break }
                self.lastStatePush = Date()
                do {
                    try await self.api.postState(snap)
                } catch let e as AgentAPI.APIError {
                    if case .replaced = e { self.handleReplaced(e) } else if case .unpaired = e { self.handleReplaced(e) } else {
                        self.stateDirty = true
                        try? await Task.sleep(for: .seconds(5))
                    }
                } catch {}
            }
            self.stateTask = nil
        }
    }

    func send(_ event: JobEvent) {
        guard isPaired, baseURL != nil else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let mode = try await self.api.postEvent(event)
                if mode == "mac" { await self.pushFromMac(event) }
            } catch let e as AgentAPI.APIError {
                self.handleReplaced(e)
            } catch {}
        }
    }

    /// APNs fallback: the relay's curl cannot do HTTP/2.
    private func pushFromMac(_ event: JobEvent) async {
        guard let data = keychain.data(Self.apnsAccount), let key = try? JSONDecoder().decode(APNsKey.self, from: data) else { return }
        guard let list = try? await api.devices() else { return }
        _ = await APNsSender(key: key).send(event, to: list)
    }

    // MARK: iPhones

    func refreshDevices() async {
        guard isPaired, baseURL != nil else { return }
        do {
            let r = try await api.sessions()
            devices = r.devices.sorted { ($0.lastSeen ?? $0.createdAt) > ($1.lastSeen ?? $1.createdAt) }
            magicLinks = r.links
        } catch let e as AgentAPI.APIError {
            handleReplaced(e)
            lastError = e.localizedDescription
        } catch {}
    }

    func createDeviceCode() async {
        do {
            deviceCode = try await api.deviceCode()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func clearDeviceCode() { deviceCode = nil }

    func revoke(_ link: AgentAPI.MagicLink) async {
        do {
            try await api.revoke(magicLinkID: link.id)
            await refreshDevices()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func revoke(_ device: AgentAPI.Device) async {
        do {
            try await api.revoke(deviceID: device.id)
            await refreshDevices()
        } catch {
            lastError = error.localizedDescription
        }
    }
}
