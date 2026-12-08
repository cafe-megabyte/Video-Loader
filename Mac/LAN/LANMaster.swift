import Foundation
import Network
import Observation
import VideoLoaderKit

/// The master side of the LAN: Bonjour, pairing, TLS-PSK connections of the clients, snapshots to them.
@Observable
final class LANMaster {
    struct PairedClient: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var pairedAt: Date
    }

    struct PendingPairing: Identifiable, Equatable {
        var id: String { clientID }
        var clientID: String
        var name: String
        var code: String
        var failures = 0
    }

    private(set) var clients: [PairedClient] = []
    private(set) var connectedClientIDs: Set<String> = []
    /// Shown as "<Mac> möchte sich verbinden" with the code.
    private(set) var pending: PendingPairing?
    private(set) var isRunning = false
    private(set) var lastError: String?

    /// Executes a client command (set by the app).
    @ObservationIgnored var commandHandler: ((Command, String) async -> CommandResult)?
    /// Current snapshot for a newly connected client.
    @ObservationIgnored var snapshotProvider: (() -> Snapshot)?

    private let settings: AppSettings
    private let keychain: Keychain
    private let masterID: String
    private let name: String
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var pairListener: NWListener?
    @ObservationIgnored private var connections: [ObjectIdentifier: FramedConnection] = [:]
    @ObservationIgnored private var pairConnection: FramedConnection?
    /// Plain connections until their first message (otherwise nothing would keep them alive).
    @ObservationIgnored private var plainConnections: [ObjectIdentifier: FramedConnection] = [:]

    init(settings: AppSettings, keychain: Keychain = Keychain()) {
        self.settings = settings
        self.keychain = keychain
        masterID = settings.macID
        name = settings.instance.macName
        if let data = settings.data("lan.clients"), let list = try? JSONDecoder().decode([PairedClient].self, from: data) {
            clients = list.filter { keychain.data(Self.keyAccount($0.id)) != nil }
        }
    }

    static func keyAccount(_ clientID: String) -> String { "lan.client.\(clientID)" }

    // MARK: Start / stop

    func start() {
        guard !isRunning else { return }
        isRunning = true
        startPairListener()
        restartListener()
    }

    func stop() {
        isRunning = false
        listener?.cancel()
        listener = nil
        pairListener?.cancel()
        pairListener = nil
        connections.values.forEach { $0.close() }
        connections = [:]
        connectedClientIDs = []
        pending = nil
        pairConnection?.close()
        pairConnection = nil
        plainConnections.values.forEach { $0.close() }
        plainConnections = [:]
    }

    private func txt() -> NWTXTRecord {
        var t = NWTXTRecord()
        t[LANService.txtMasterID] = masterID
        return t
    }

    private func startPairListener() {
        do {
            let l = try NWListener(using: LANService.plainParameters())
            l.service = NWListener.Service(name: name, type: LANService.pairType, txtRecord: txt())
            l.newConnectionHandler = { [weak self] c in
                MainActor.assumeIsolated { self?.acceptPair(c) }
            }
            l.stateUpdateHandler = { [weak self] s in
                MainActor.assumeIsolated { if case .failed(let e) = s { self?.lastError = "LAN: \(e)" } }
            }
            l.start(queue: .main)
            pairListener = l
        } catch {
            lastError = "LAN: \(error.localizedDescription)"
        }
    }

    /// The TLS listener knows every client key plus the pairing key of a pending request. A change of the key set
    /// restarts it (existing connections stay).
    private func restartListener() {
        guard isRunning else { return }
        listener?.cancel()
        var psks = clients.compactMap { c in keychain.data(Self.keyAccount(c.id)).map { (identity: c.id, key: $0) } }
        if let p = pending {
            psks.append((LANService.pairIdentity(p.clientID), LANService.pairingKey(code: p.code, clientID: p.clientID)))
        }
        do {
            let l = try NWListener(using: LANService.tlsParameters(psks: psks))
            l.service = NWListener.Service(name: name, type: LANService.type, txtRecord: txt())
            l.newConnectionHandler = { [weak self] c in
                MainActor.assumeIsolated { self?.accept(c) }
            }
            l.stateUpdateHandler = { [weak self] s in
                MainActor.assumeIsolated { if case .failed(let e) = s { self?.lastError = "LAN: \(e)" } }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            lastError = "LAN: \(error.localizedDescription)"
        }
    }

    // MARK: Pairing (plain listener)

    private func acceptPair(_ c: NWConnection) {
        let fc = FramedConnection(c)
        plainConnections[ObjectIdentifier(fc)] = fc
        fc.onMessage = { [weak self, weak fc] msg in
            guard let self, let fc else { return }
            switch msg {
            case let .pairRequest(v, clientID, clientName):
                guard v == WireProtocol.version else {
                    fc.send(.versionMismatch(masterVersion: WireProtocol.version))
                    return
                }
                self.pairConnection?.close()
                self.pairConnection = fc
                self.pending = PendingPairing(clientID: clientID, name: clientName, code: LANService.sixDigitCode())
                self.restartListener()
                fc.send(.pairPending)
            case .unpairNotice(let clientID):
                self.removeClient(clientID)
                fc.close()
            default:
                fc.close()
            }
        }
        fc.onState = { [weak self, weak fc] state in
            guard let self, let fc else { return }
            switch state {
            case .cancelled, .failed: self.plainConnections[ObjectIdentifier(fc)] = nil
            default: break
            }
            if case .cancelled = state, self.pairConnection === fc, let p = self.pending, !self.isPairingDone(p.clientID) {
                // The client gave up (closed the dialog).
                self.cancelPairing()
            }
            if case .failed = state, self.pairConnection === fc { self.cancelPairing() }
        }
        fc.start()
    }

    private func isPairingDone(_ clientID: String) -> Bool { clients.contains { $0.id == clientID } }

    /// Master closes the code dialog.
    func cancelPairing() {
        guard pending != nil else { return }
        pending = nil
        pairConnection?.send(.pairRejected("Abgebrochen"))
        pairConnection?.close()
        pairConnection = nil
        restartListener()
    }

    // MARK: TLS connections

    private func accept(_ c: NWConnection) {
        let fc = FramedConnection(c)
        let key = ObjectIdentifier(fc)
        connections[key] = fc
        fc.onMessage = { [weak self, weak fc] msg in
            guard let self, let fc else { return }
            self.handle(msg, from: fc)
        }
        fc.onState = { [weak self, weak fc] state in
            guard let self, let fc else { return }
            switch state {
            case .failed, .cancelled:
                if !fc.isReady, var p = self.pending {
                    // Failed handshake while a pairing is pending (wrong code): after 3 the request ends.
                    p.failures += 1
                    self.pending = p
                    if p.failures >= 3 {
                        self.cancelPairing()
                    } else {
                        // The client cannot see the failed handshake itself (Bonjour endpoints stay "preparing").
                        self.pairConnection?.send(.pairCodeWrong(remaining: 3 - p.failures))
                    }
                }
                self.connections[ObjectIdentifier(fc)] = nil
                self.refreshConnected()
            default:
                break
            }
        }
        fc.start()
        _ = key
    }

    private func handle(_ msg: LANMessage, from fc: FramedConnection) {
        switch msg {
        case let .pairHello(v, clientID):
            guard v == WireProtocol.version, let p = pending, p.clientID == clientID else {
                fc.send(.error("Keine passende Kopplungsanfrage."))
                fc.close()
                return
            }
            let key = LANService.randomKey()
            keychain.set(key, for: Self.keyAccount(clientID))
            clients.removeAll { $0.id == clientID }
            clients.append(PairedClient(id: clientID, name: p.name, pairedAt: Date()))
            saveClients()
            pending = nil
            pairConnection?.close()
            pairConnection = nil
            fc.send(.pairKey(key))
            restartListener()
        case let .hello(v, clientID, clientName):
            guard v == WireProtocol.version else {
                fc.send(.versionMismatch(masterVersion: WireProtocol.version))
                fc.close()
                return
            }
            guard let i = clients.firstIndex(where: { $0.id == clientID }) else {
                fc.send(.error("Nicht gekoppelt."))
                fc.close()
                return
            }
            if clients[i].name != clientName {
                clients[i].name = clientName
                saveClients()
            }
            fc.clientID = clientID
            fc.send(.welcome(v: WireProtocol.version, masterID: masterID, masterName: name))
            if let s = snapshotProvider?() { fc.send(.snapshot(s)) }
            refreshConnected()
        case let .command(id, command):
            guard let clientID = fc.clientID else { return }
            guard command.v == WireProtocol.version else {
                fc.send(.result(id: id, .failure(WireProtocol.updateMessage)))
                return
            }
            Task { [weak self, weak fc] in
                let result = await self?.commandHandler?(command, clientID) ?? .failure("Master nicht bereit.")
                fc?.send(.result(id: id, result))
            }
        case .unpair(let clientID):
            removeClient(clientID)
            fc.close()
        default:
            break
        }
    }

    private func refreshConnected() {
        connectedClientIDs = Set(connections.values.compactMap { $0.isClosed ? nil : $0.clientID })
    }

    // MARK: Distribution

    func broadcast(_ snapshot: Snapshot) {
        for c in connections.values where c.clientID != nil && !c.isClosed { c.send(.snapshot(snapshot)) }
    }

    func broadcast(_ event: JobEvent) {
        for c in connections.values where c.clientID != nil && !c.isClosed { c.send(.event(event)) }
    }

    // MARK: Clients

    /// "Trennen" on the master side.
    func removeClient(_ clientID: String) {
        keychain.remove(Self.keyAccount(clientID))
        clients.removeAll { $0.id == clientID }
        saveClients()
        for c in connections.values where c.clientID == clientID {
            c.send(.unpair(clientID: clientID))
            c.close()
        }
        refreshConnected()
        restartListener()
    }

    private func saveClients() {
        settings.set(data: try? JSONEncoder().encode(clients), "lan.clients")
    }
}
