import Foundation
import Network
import Observation
import VideoLoaderKit

/// The client side: finds masters via Bonjour, pairs with a code, keeps a TLS-PSK connection, shows the
/// master's snapshot and sends commands (Plan.md, "LAN roles and pairing").
@Observable
final class LANClient {
    struct DiscoveredMac: Identifiable, Hashable {
        var id: String { masterID }
        var masterID: String
        var name: String
        var endpoint: NWEndpoint
    }

    struct Pairing: Codable, Equatable {
        var masterID: String
        var masterName: String
    }

    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    enum PairingStep: Equatable {
        case idle
        case requesting(String)
        /// The master shows the code, the user types it here.
        case waitingForCode(String)
        case verifying
        case failed(String)
    }

    /// Masters that offer pairing (without this instance).
    private(set) var discovered: [DiscoveredMac] = []
    private(set) var pairing: Pairing?
    private(set) var status: Status = .disconnected
    private(set) var snapshot: Snapshot?
    private(set) var pairingStep: PairingStep = .idle

    @ObservationIgnored var onEvent: ((JobEvent) -> Void)?
    /// The master removed this client.
    @ObservationIgnored var onUnpaired: (() -> Void)?
    /// Pairing with a master succeeded (this Mac is a client from now on).
    @ObservationIgnored var onPaired: (() -> Void)?

    private let settings: AppSettings
    private let keychain: Keychain
    private var clientID: String { settings.macID }
    @ObservationIgnored private var pairBrowser: NWBrowser?
    @ObservationIgnored private var serviceBrowser: NWBrowser?
    @ObservationIgnored private var serviceEndpoints: [String: NWEndpoint] = [:]
    @ObservationIgnored private var connection: FramedConnection?
    @ObservationIgnored private var pairPlain: FramedConnection?
    @ObservationIgnored private var pairTLS: FramedConnection?
    @ObservationIgnored private var pairTarget: DiscoveredMac?
    @ObservationIgnored private var pending: [UUID: CheckedContinuation<CommandResult, Never>] = [:]
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var acceptNextSnapshot = false

    static let keyAccount = "lan.masterKey"

    init(settings: AppSettings, keychain: Keychain = Keychain()) {
        self.settings = settings
        self.keychain = keychain
        if let data = settings.data("lan.pairing"), let p = try? JSONDecoder().decode(Pairing.self, from: data),
           keychain.data(Self.keyAccount) != nil {
            pairing = p
        }
    }

    var isPaired: Bool { pairing != nil }

    // MARK: Discovery

    func startBrowsing() {
        guard pairBrowser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: LANService.pairType, domain: nil), using: LANService.plainParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.updateDiscovered(results) }
        }
        b.start(queue: .main)
        pairBrowser = b
        let s = NWBrowser(for: .bonjourWithTXTRecord(type: LANService.type, domain: nil), using: LANService.plainParameters())
        s.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.updateServices(results) }
        }
        s.start(queue: .main)
        serviceBrowser = s
    }

    func stopBrowsing() {
        pairBrowser?.cancel()
        pairBrowser = nil
        serviceBrowser?.cancel()
        serviceBrowser = nil
    }

    private static func info(_ r: NWBrowser.Result) -> (id: String, name: String)? {
        guard case let .service(name, _, _, _) = r.endpoint else { return nil }
        guard case let .bonjour(txt) = r.metadata, let id = txt[LANService.txtMasterID] else { return nil }
        return (id, name)
    }

    private func updateDiscovered(_ results: Set<NWBrowser.Result>) {
        discovered = results.compactMap { r in
            guard let i = Self.info(r), i.id != settings.macID else { return nil }
            return DiscoveredMac(masterID: i.id, name: i.name, endpoint: r.endpoint)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sendPendingUnpairNotice()
    }

    private func updateServices(_ results: Set<NWBrowser.Result>) {
        var map: [String: NWEndpoint] = [:]
        for r in results { if let i = Self.info(r) { map[i.id] = r.endpoint } }
        serviceEndpoints = map
        if pairing != nil, status != .connected, connection == nil { connect() }
        if case .verifying = pairingStep {} else if case .waitingForCode = pairingStep {} else { return }
    }

    // MARK: Pairing

    /// Step 1: ask the master (plain); it shows a code.
    func requestPairing(with mac: DiscoveredMac) {
        cancelPairingAttempt()
        pairTarget = mac
        pairingStep = .requesting(mac.name)
        let fc = FramedConnection(NWConnection(to: mac.endpoint, using: LANService.plainParameters()))
        fc.onMessage = { [weak self] msg in
            guard let self else { return }
            switch msg {
            case .pairPending: self.pairingStep = .waitingForCode(mac.name)
            case .pairCodeWrong:
                self.codeWasWrong(mac.name)
            case .pairRejected(let why):
                self.pairTLS?.close()
                self.pairTLS = nil
                self.pairingStep = .failed(why == "Abgebrochen" ? "\(mac.name) hat die Kopplung abgebrochen (oder dreimal falscher Code)." : why)
            case .versionMismatch: self.pairingStep = .failed(WireProtocol.updateMessage)
            default: break
            }
        }
        fc.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                fc.send(.pairRequest(v: WireProtocol.version, clientID: self.clientID, name: self.settings.instance.macName))
            case .failed(let e):
                self.pairingStep = .failed("\(mac.name) nicht erreichbar: \(e)")
            default: break
            }
        }
        fc.start()
        pairPlain = fc
    }

    /// Step 2: the code the master shows. Connects with the pairing PSK; the master sends our own key.
    func submitCode(_ code: String) {
        guard let mac = pairTarget else { return }
        guard let endpoint = serviceEndpoints[mac.masterID] else {
            pairingStep = .failed("\(mac.name) bietet keinen Dienst an.")
            return
        }
        pairingStep = .verifying
        pairTLS?.close()
        let key = LANService.pairingKey(code: code, clientID: clientID)
        let params = LANService.tlsParameters(psks: [(LANService.pairIdentity(clientID), key)])
        let fc = FramedConnection(NWConnection(to: endpoint, using: params))
        fc.onMessage = { [weak self] msg in
            guard let self else { return }
            switch msg {
            case .pairKey(let k):
                self.keychain.set(k, for: Self.keyAccount)
                self.pairing = Pairing(masterID: mac.masterID, masterName: mac.name)
                self.settings.set(data: try? JSONEncoder().encode(self.pairing), "lan.pairing")
                self.pairingStep = .idle
                self.cancelPairingAttempt()
                self.connect()
                self.onPaired?()
            case .error(let m):
                self.pairingStep = .failed(m)
            default: break
            }
        }
        fc.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                fc.send(.pairHello(v: WireProtocol.version, clientID: self.clientID))
            case .failed, .waiting:
                if self.pairingStep == .verifying {
                    self.pairingStep = .waitingForCode(mac.name)
                    self.lastCodeWrong = true
                }
                fc.close()
            default: break
            }
        }
        lastCodeWrong = false
        fc.start()
        pairTLS = fc
        // Fallback: no answer at all within 10 s counts as a wrong code.
        Task { [weak self, weak fc] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, let fc, self.pairTLS === fc, self.pairingStep == .verifying else { return }
            self.codeWasWrong(mac.name)
        }
    }

    private func codeWasWrong(_ name: String) {
        guard pairingStep == .verifying else { return }
        pairTLS?.close()
        pairTLS = nil
        lastCodeWrong = true
        pairingStep = .waitingForCode(name)
    }

    /// Name of the Mac we are pairing with.
    var pairingName: String? { pairTarget?.name }

    /// The previous code was wrong (handshake failed).
    private(set) var lastCodeWrong = false

    func cancelPairingAttempt() {
        pairPlain?.close()
        pairPlain = nil
        pairTLS?.close()
        pairTLS = nil
        if case .idle = pairingStep {} else if pairing == nil { pairingStep = .idle }
        lastCodeWrong = false
    }

    // MARK: Connection

    func connect() {
        guard let pairing, let key = keychain.data(Self.keyAccount) else { return }
        guard connection == nil else { return }
        guard let endpoint = serviceEndpoints[pairing.masterID] else {
            status = .connecting
            scheduleReconnect()
            return
        }
        status = .connecting
        let fc = FramedConnection(NWConnection(to: endpoint, using: LANService.tlsParameters(psks: [(clientID, key)])))
        fc.onMessage = { [weak self] msg in self?.handle(msg) }
        fc.onState = { [weak self, weak fc] state in
            guard let self else { return }
            switch state {
            case .ready:
                fc?.send(.hello(v: WireProtocol.version, clientID: self.clientID, name: self.settings.instance.macName))
            case .failed, .cancelled, .waiting:
                if self.connection === fc {
                    fc?.close()
                    self.connection = nil
                    if self.pairing != nil {
                        if case .failed = self.status {} else { self.status = .connecting }
                        self.failPending()
                        self.scheduleReconnect()
                    }
                }
            default: break
            }
        }
        connection = fc
        fc.start()
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.pairing != nil, self.connection == nil else { return }
            self.connect()
        }
    }

    private func handle(_ msg: LANMessage) {
        switch msg {
        case .welcome(_, _, let masterName):
            status = .connected
            acceptNextSnapshot = true
            if var p = pairing, p.masterName != masterName {
                p.masterName = masterName
                pairing = p
                settings.set(data: try? JSONEncoder().encode(p), "lan.pairing")
            }
        case .snapshot(let s):
            if s.v != WireProtocol.version {
                status = .failed(WireProtocol.updateMessage)
            } else if acceptNextSnapshot || (snapshot.map({ $0.version <= s.version || $0.masterID != s.masterID }) ?? true) {
                // The first snapshot of a connection always counts (the master may have restarted).
                acceptNextSnapshot = false
                snapshot = s
            }
        case let .result(id, result):
            pending.removeValue(forKey: id)?.resume(returning: result)
        case .event(let e):
            onEvent?(e)
        case .unpair:
            forget()
            onUnpaired?()
        case .versionMismatch:
            status = .failed(WireProtocol.updateMessage)
            connection?.close()
        case .error(let m):
            status = .failed(m)
        default:
            break
        }
    }

    // MARK: Commands

    func send(_ command: Command, timeout: Duration = .seconds(30)) async -> CommandResult {
        guard let c = connection, status == .connected else {
            return .failure("Verbindung zu \(pairing?.masterName ?? "Mac") getrennt.")
        }
        let id = UUID()
        return await withCheckedContinuation { cont in
            pending[id] = cont
            c.send(.command(id: id, command))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.pending.removeValue(forKey: id)?.resume(returning: .failure("Zeitüberschreitung."))
            }
        }
    }

    private func failPending() {
        let p = pending
        pending = [:]
        p.values.forEach { $0.resume(returning: .failure("Verbindung getrennt.")) }
    }

    // MARK: Disconnect

    /// "Trennen": deletes the key at once and tells the master if it is reachable; otherwise the notice goes out
    /// when it is seen next time.
    func disconnect() {
        if let p = pairing {
            if let c = connection, status == .connected {
                c.send(.unpair(clientID: clientID))
            } else {
                settings.set(p.masterID, "lan.pendingUnpair")
            }
        }
        forget()
    }

    private func forget() {
        keychain.remove(Self.keyAccount)
        pairing = nil
        settings.set(data: nil, "lan.pairing")
        reconnectTask?.cancel()
        connection?.close()
        connection = nil
        snapshot = nil
        status = .disconnected
        failPending()
        sendPendingUnpairNotice()
    }

    private func sendPendingUnpairNotice() {
        guard let masterID = settings.string("lan.pendingUnpair"),
              let mac = discovered.first(where: { $0.masterID == masterID }) else { return }
        let fc = FramedConnection(NWConnection(to: mac.endpoint, using: LANService.plainParameters()))
        let id = clientID
        fc.onState = { [weak self] state in
            if case .ready = state {
                fc.send(.unpairNotice(clientID: id))
                self?.settings.set(nil, "lan.pendingUnpair")
                Task { try? await Task.sleep(for: .seconds(1)); fc.close() }
            }
        }
        fc.start()
    }
}
