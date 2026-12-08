import CryptoKit
import Foundation
import Network
import VideoLoaderKit

/// Messages between Macs (Plan.md, "LAN roles and pairing"). Every message travels as 4-byte length + JSON.
nonisolated enum LANMessage: Codable, Sendable {
    // Plain pairing listener (_videoload-pair._tcp)
    case pairRequest(v: Int, clientID: String, name: String)
    /// Master shows the code; the client may now connect with the pairing PSK.
    case pairPending
    case pairRejected(String)
    /// A handshake with the pairing key failed (wrong code); `remaining` attempts are left.
    case pairCodeWrong(remaining: Int)
    /// Client removed the pairing while the master was offline.
    case unpairNotice(clientID: String)

    // TLS-PSK listener (_videoloader._tcp)
    /// First message on a pairing connection (identity "pair:<clientID>").
    case pairHello(v: Int, clientID: String)
    /// The client's own random 256-bit key.
    case pairKey(Data)
    /// First message on a normal connection.
    case hello(v: Int, clientID: String, name: String)
    case welcome(v: Int, masterID: String, masterName: String)
    case snapshot(Snapshot)
    case command(id: UUID, Command)
    case result(id: UUID, CommandResult)
    case event(JobEvent)
    case unpair(clientID: String)
    case versionMismatch(masterVersion: Int)
    case error(String)
}

nonisolated enum LANService {
    static let type = "_videoloader._tcp"
    static let pairType = "_videoload-pair._tcp"
    static let txtMasterID = "id"

    /// TLS 1.2 with a PSK cipher suite, like Apple's sample "Building a custom peer-to-peer protocol".
    static func tlsParameters(psks: [(identity: String, key: Data)]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let opts = tls.securityProtocolOptions
        var list = psks
        if list.isEmpty {
            // A listener without any key accepts nobody; give it a random, unknown one.
            list = [("none-\(UUID().uuidString)", Data(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }))]
        }
        for (identity, key) in list {
            sec_protocol_options_add_pre_shared_key(opts, dispatchData(key), dispatchData(Data(identity.utf8)))
        }
        sec_protocol_options_append_tls_ciphersuite(opts, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(opts, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(opts, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let p = NWParameters(tls: tls, tcp: tcp)
        p.includePeerToPeer = false
        return p
    }

    static func plainParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// Key for the pairing handshake: HKDF(code, salt = clientID).
    static func pairingKey(code: String, clientID: String) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)), salt: Data(clientID.utf8),
                                         info: Data("videoload-pair".utf8), outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    static func pairIdentity(_ clientID: String) -> String { "pair:\(clientID)" }

    static func randomKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func sixDigitCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    private static func dispatchData(_ d: Data) -> __DispatchData {
        d.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    }
}

/// NWConnection with length-prefixed JSON messages. All callbacks run on the main queue.
final class FramedConnection {
    let connection: NWConnection
    var onMessage: ((LANMessage) -> Void)?
    /// nil = ready; an error = failed/cancelled.
    var onState: ((NWConnection.State) -> Void)?
    var clientID: String?
    private(set) var isReady = false
    private(set) var isClosed = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    self.isReady = true
                    self.receiveNext()
                case .failed, .cancelled:
                    self.isClosed = true
                default: break
                }
                self.onState?(state)
            }
        }
        connection.start(queue: .main)
    }

    func send(_ message: LANMessage) {
        guard !isClosed, let body = try? WireProtocol.makeEncoder().encode(message) else { return }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        connection.cancel()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, complete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard error == nil, let header, header.count == 4 else {
                    if complete || error != nil { self.close(); self.onState?(.cancelled) }
                    return
                }
                let length = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard length > 0, length < 64 * 1024 * 1024 else { self.close(); self.onState?(.cancelled); return }
                self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
                    MainActor.assumeIsolated {
                        guard error == nil, let body, body.count == length else { self.close(); self.onState?(.cancelled); return }
                        if let msg = try? WireProtocol.makeDecoder().decode(LANMessage.self, from: body) {
                            self.onMessage?(msg)
                        }
                        if !self.isClosed { self.receiveNext() }
                    }
                }
            }
        }
    }
}
