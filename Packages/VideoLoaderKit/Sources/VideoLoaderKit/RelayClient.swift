import Foundation

/// App side of the relay (iPhone app and Share Extension): set up with a code, probe, start, cancel, retry,
/// clear and the long poll on the state (Plan.md, "Relay endpoints").
public struct RelayClient: Sendable {
    public let baseURL: URL
    public var token: String?
    public var session: URLSession

    public init(baseURL: URL, token: String?, session: URLSession = RelayClient.makeSession()) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    public static func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.waitsForConnectivity = false
        c.httpAdditionalHeaders = ["User-Agent": "Video-Loader-iOS"]
        return URLSession(configuration: c)
    }

    public enum RelayError: Error, LocalizedError, Equatable {
        /// No Server-Mac paired, or it was not seen lately ("Mac nicht erreichbar").
        case agentOffline(name: String?)
        case probeTimeout
        /// The device was removed on the Server-Mac ("Neu einrichten").
        case deviceRevoked
        case wrongCode
        case codeExpired
        case wait(Int)
        case versionMismatch
        /// The browser's login code is unknown or expired.
        case webLoginGone
        /// The browser's login was already approved or denied.
        case webLoginAnswered
        case server(Int, String)
        case transport(String)

        public var errorDescription: String? {
            switch self {
            case .agentOffline(let n): return "\(n ?? "Mac") nicht erreichbar."
            case .probeTimeout: return "Die Analyse dauert zu lange."
            case .deviceRevoked: return "Dieses iPhone wurde entfernt. Bitte neu einrichten."
            case .wrongCode: return "Der Code stimmt nicht."
            case .codeExpired: return "Der Code ist abgelaufen oder schon benutzt."
            case .wait(let s): return "Zu viele Fehlversuche. Bitte \(s) s warten."
            case .versionMismatch: return WireProtocol.updateMessage
            case .webLoginGone: return "Der Anmelde-Code ist abgelaufen. Bitte im Browser einen neuen QR-Code erzeugen."
            case .webLoginAnswered: return "Diese Anmeldung wurde schon beantwortet."

            case let .server(c, e): return "Server: \(e) (HTTP \(c))"
            case .transport(let m): return "Server nicht erreichbar: \(m)"
            }
        }
    }

    // MARK: Transport

    func request(_ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval = 30) async throws -> Data {
        let base = baseURL.absoluteString.hasSuffix("/") ? String(baseURL.absoluteString.dropLast()) : baseURL.absoluteString
        guard let url = URL(string: base + "/" + path) else { throw RelayError.transport("bad URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw RelayError.transport(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return data }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let error = obj["error"] as? String ?? "http_\(code)"
        switch error {
        case "agent_offline": throw RelayError.agentOffline(name: (obj["agent"] as? [String: Any])?["name"] as? String)
        case "probe_timeout": throw RelayError.probeTimeout
        case "device_revoked", "unauthorized": throw RelayError.deviceRevoked
        case "wrong_code", "bad_code": throw RelayError.wrongCode
        case "code_expired": throw RelayError.codeExpired
        case "login_wait": throw RelayError.wait(obj["retry_after"] as? Int ?? 60)
        case "version_mismatch": throw RelayError.versionMismatch
        case "unknown_login", "login_expired": throw RelayError.webLoginGone
        case "login_answered": throw RelayError.webLoginAnswered
        default: throw RelayError.server(code, error)
        }
    }

    func send<T: Encodable>(_ method: String, _ path: String, _ value: T, timeout: TimeInterval = 30) async throws -> Data {
        try await request(method, path, body: WireProtocol.makeEncoder().encode(value), timeout: timeout)
    }

    // MARK: Set up

    public struct ClaimAnswer: Sendable {
        public var token: String
        public var serverMac: String?
    }

    /// Code (6 digits) → device token.
    public func claim(code: String, deviceID: String, name: String) async throws -> ClaimAnswer {
        struct Body: Encodable { let v: Int; let code: String; let deviceId: String; let name: String }
        let data = try await send("POST", "api/devices/claim", Body(v: WireProtocol.version, code: code, deviceId: deviceID, name: name))
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let token = obj["token"] as? String else { throw RelayError.server(200, "no_token") }
        return ClaimAnswer(token: token, serverMac: obj["serverMac"] as? String)
    }

    public func registerAPNs(token: String, environment: String) async throws {
        struct Body: Encodable { let v: Int; let token: String; let env: String }
        _ = try await send("POST", "api/devices/apns", Body(v: WireProtocol.version, token: token, env: environment))
    }

    public func rename(_ name: String) async throws {
        struct Body: Encodable { let v: Int; let name: String }
        _ = try await send("POST", "api/devices/me", Body(v: WireProtocol.version, name: name))
    }

    // MARK: Web app login (QR code in the browser → Ja/Nein in the app)

    /// A browser waiting for approval (videoloader://web-login?c=<code>).
    public struct WebLogin: Codable, Sendable, Equatable {
        public var name: String
        public var ip: String
        public var userAgent: String?
        public var created: Date
        public var expiresAt: Date
    }

    public func webLogin(code: String) async throws -> WebLogin {
        let data = try await request("GET", "api/web/login/\(try Self.loginCode(code))")
        return try WireProtocol.makeDecoder().decode(WebLogin.self, from: data)
    }

    public func answerWebLogin(code: String, approve: Bool) async throws {
        struct Body: Encodable { let v: Int; let approve: Bool }
        _ = try await send("POST", "api/web/login/\(try Self.loginCode(code))/answer", Body(v: WireProtocol.version, approve: approve))
    }

    static func loginCode(_ code: String) throws -> String {
        guard code.count == 22, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw RelayError.server(400, "unknown_login")
        }
        return code
    }

    // MARK: Sessions (as in the web app's "Sitzungen")

    /// An active device: an iPhone (kind "app") or a browser (kind "web").
    public struct Session: Codable, Sendable, Identifiable, Equatable {
        public var id: String
        public var kind: String
        public var name: String
        /// "code" (6 digits), "qr" (approved in the app) or "magic" (magic link).
        public var via: String
        public var ip: String?
        public var created: Date
        public var lastSeen: Date
        public var approvedBy: String?
        /// This device itself.
        public var current: Bool

        public var isBrowser: Bool { kind == "web" }

        /// "Browser · per QR-Code bestätigt von …" – the same wording as the web app.
        public var originText: String {
            let by = approvedBy.map { " von \($0)" } ?? ""
            switch via {
            case "qr": return "Browser · per QR-Code bestätigt\(by)"
            case "magic": return "Browser · per Magic-Link\(by)"
            default: return isBrowser ? "Browser" : "App · eingerichtet per Code"
            }
        }
    }

    /// An open (unused, not expired) magic link.
    public struct MagicLink: Codable, Sendable, Identifiable, Equatable {
        public var id: String
        public var created: Date
        public var expiresAt: Date
        public var createdBy: String?
    }

    public struct Sessions: Codable, Sendable, Equatable {
        public var sessions: [Session]
        public var links: [MagicLink]
    }

    /// A newly created magic link; the URL is only available now.
    public struct NewMagicLink: Codable, Sendable, Equatable {
        public var id: String
        public var url: URL
        public var expiresAt: Date
    }

    public func sessions() async throws -> Sessions {
        try WireProtocol.makeDecoder().decode(Sessions.self, from: try await request("GET", "api/web/sessions"))
    }

    /// Ends a session (iPhone or browser). Ending one's own means signing out.
    public func revoke(sessionID: String) async throws {
        _ = try await request("POST", "api/devices/\(try Self.hexID(sessionID))/revoke", body: Data("{}".utf8))
    }

    /// Ends this device's own session on the server (Abmelden).
    public func logout() async throws {
        let data = try await request("GET", "api/web/me")
        guard let id = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["id"] as? String else {
            throw RelayError.server(200, "no_id")
        }
        try await revoke(sessionID: id)
    }

    public func createMagicLink() async throws -> NewMagicLink {
        try WireProtocol.makeDecoder().decode(NewMagicLink.self, from: try await request("POST", "api/web/magic", body: Data("{}".utf8)))
    }

    public func revokeMagicLink(id: String) async throws {
        _ = try await request("POST", "api/web/magic/\(try Self.hexID(id))/revoke", body: Data("{}".utf8))
    }

    static func hexID(_ id: String) throws -> String {
        guard id.count == 32, id.allSatisfy(\.isHexDigit) else { throw RelayError.server(400, "bad_id") }
        return id.lowercased()
    }

    // MARK: Probe

    /// Relay → Server-Mac → yt-dlp -J → reduced ProbeResult back. Polls until the result is there.
    public func probe(url: String, alt: Bool, wait: Int = 20) async throws -> ProbeResult {
        let created = try await send("POST", "api/probe", Command.probe(url, alt: alt))
        guard let id = ((try? JSONSerialization.jsonObject(with: created)) as? [String: Any])?["id"] as? String else {
            throw RelayError.server(200, "no_id")
        }
        while true {
            try Task.checkCancellation()
            let data = try await request("GET", "api/probe/\(id)?wait=\(wait)", timeout: TimeInterval(wait + 20))
            struct Answer: Decodable { let status: String; let result: CommandResult? }
            let a = try WireProtocol.makeDecoder().decode(Answer.self, from: data)
            if a.status == "done" {
                guard let r = a.result else { throw RelayError.server(200, "no_result") }
                if let p = r.probe, r.ok { return p }
                throw RelayError.server(200, r.error ?? "Analyse fehlgeschlagen.")
            }
        }
    }

    // MARK: Jobs

    public func start(_ request: StartRequest) async throws {
        _ = try await send("POST", "api/jobs", Command.start(request))
    }

    public func cancel(jobID: UUID) async throws {
        _ = try await send("POST", "api/jobs/\(jobID.uuidString)/cancel", Command.cancel(jobID))
    }

    public func retry(jobID: UUID, alt: Bool, choice: FormatChoice? = nil, formats: [Format]? = nil) async throws {
        _ = try await send("POST", "api/jobs/\(jobID.uuidString)/retry", Command.retry(jobID, alt: alt, choice: choice, formats: formats))
    }

    public func clear() async throws {
        _ = try await send("POST", "api/clear", Command.clear)
    }

    // MARK: State

    public struct AgentInfo: Codable, Sendable, Equatable {
        public var name: String
        public var online: Bool
        public var lastSeen: Date
    }

    public struct StateAnswer: Codable, Sendable {
        public var v: Int
        public var version: Int
        public var snapshot: Snapshot?
        public var unchanged: Bool?
        public var agent: AgentInfo?
    }

    /// Long poll: returns as soon as the version differs from `since` (or after `wait` with `unchanged`).
    public func state(since: Int, wait: Int) async throws -> StateAnswer {
        let data = try await request("GET", "api/state?since=\(since)&wait=\(wait)", timeout: TimeInterval(wait + 20))
        return try WireProtocol.makeDecoder().decode(StateAnswer.self, from: data)
    }
}
