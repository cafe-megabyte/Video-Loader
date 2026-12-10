import Foundation
import VideoLoaderKit

/// HTTP client for the relay's pairing and agent endpoints (Plan.md, "PHP relay").
nonisolated struct AgentAPI: Sendable {
    let baseURL: URL
    var token: String?
    var session: URLSession

    init(baseURL: URL, token: String?, session: URLSession = AgentAPI.makeSession()) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    static func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.waitsForConnectivity = false
        c.httpAdditionalHeaders = ["User-Agent": "Video-Loader-Mac"]
        return URLSession(configuration: c)
    }

    // MARK: Errors

    enum APIError: Error, LocalizedError, Equatable {
        case replaced(name: String, at: Date)
        case unpaired
        case wrongPassword(retryAfter: Int?)
        case wait(Int)
        case versionMismatch
        case http(Int, String)
        case transport(String)

        var errorDescription: String? {
            switch self {
            case let .replaced(name, at):
                return "Abgelöst durch \(name) am \(at.formatted(date: .abbreviated, time: .shortened))."
            case .unpaired: return "Dieser Mac ist nicht mehr mit dem Server gekoppelt."
            case .wrongPassword(let s): return s.map { "Falsches Passwort. Nächster Versuch in \($0) s." } ?? "Falsches Passwort."
            case .wait(let s): return "Zu viele Fehlversuche. Nächster Versuch in \(s) s."
            case .versionMismatch: return WireProtocol.updateMessage
            case let .http(code, error): return "Server: \(error) (HTTP \(code))"
            case .transport(let m): return "Server nicht erreichbar: \(m)"
            }
        }
    }

    // MARK: Requests

    func request(_ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval = 30) async throws -> Data {
        let base = baseURL.absoluteString.hasSuffix("/") ? String(baseURL.absoluteString.dropLast()) : baseURL.absoluteString
        guard let url = URL(string: base + "/" + path) else { throw APIError.transport("bad URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return data }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let error = obj["error"] as? String ?? "http_\(code)"
        switch error {
        case "agent_replaced":
            let by = obj["by"] as? [String: Any]
            let at = (by?["at"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            throw APIError.replaced(name: by?["name"] as? String ?? "?", at: at)
        case "agent_unpaired", "unauthorized": throw APIError.unpaired
        case "wrong_password": throw APIError.wrongPassword(retryAfter: obj["retry_after"] as? Int)
        case "login_wait": throw APIError.wait(obj["retry_after"] as? Int ?? 60)
        case "version_mismatch": throw APIError.versionMismatch
        default: throw APIError.http(code, error)
        }
    }

    func json(_ method: String, _ path: String, _ body: [String: Any]? = nil, timeout: TimeInterval = 30) async throws -> [String: Any] {
        var b = body
        if b != nil { b!["v"] = WireProtocol.version }
        let data = try await request(method, path, body: b.flatMap { try? JSONSerialization.data(withJSONObject: $0) }, timeout: timeout)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // MARK: Pairing

    struct ClaimResult: Sendable {
        var token: String
        var pairedAt: Date
        var replacedName: String?
        var replacedAt: Date?
        var apns: APNsKey?
    }

    func claim(password: String, macID: String, macName: String) async throws -> ClaimResult {
        let r = try await json("POST", "api/pair/claim", ["password": password, "macId": macID, "macName": macName])
        guard let token = r["token"] as? String else { throw APIError.http(200, "no_token") }
        let replaced = r["replaced"] as? [String: Any]
        var apns: APNsKey?
        if let a = r["apns"] as? [String: Any], let key = a["key"] as? String, let keyID = a["keyID"] as? String,
           let teamID = a["teamID"] as? String, let topic = a["topic"] as? String {
            apns = APNsKey(p8: key, keyID: keyID, teamID: teamID, topic: topic)
        }
        return ClaimResult(token: token,
                           pairedAt: (r["pairedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date(),
                           replacedName: replaced?["name"] as? String,
                           replacedAt: (replaced?["at"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
                           apns: apns)
    }

    // MARK: Agent

    struct RelayCommand: Sendable {
        var id: String
        var command: Command
    }

    func commands(wait: Int) async throws -> [RelayCommand] {
        let data = try await request("GET", "api/agent/commands?wait=\(wait)", timeout: TimeInterval(wait + 20))
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["commands"] as? [[String: Any]] else { return [] }
        return list.compactMap { c in
            guard let id = c["id"] as? String, let payload = c["payload"],
                  let pd = try? JSONSerialization.data(withJSONObject: payload),
                  let cmd = try? WireProtocol.makeDecoder().decode(Command.self, from: pd) else { return nil }
            return RelayCommand(id: id, command: cmd)
        }
    }

    func probeResult(id: String, result: CommandResult) async throws {
        let body = try WireProtocol.makeEncoder().encode(result)
        _ = try await request("POST", "api/agent/probe/\(id)", body: body)
    }

    func postState(_ snapshot: Snapshot) async throws {
        struct Body: Encodable { let v: Int; let version: Int; let snapshot: Snapshot }
        let body = try WireProtocol.makeEncoder().encode(Body(v: WireProtocol.version, version: snapshot.version, snapshot: snapshot))
        _ = try await request("POST", "api/agent/state", body: body)
    }

    /// "server": the relay pushed; "mac": the Mac must push itself (curl without HTTP/2).
    func postEvent(_ event: JobEvent) async throws -> String {
        struct Body: Encodable { let v: Int; let event: JobEvent }
        let data = try await request("POST", "api/agent/event", body: WireProtocol.makeEncoder().encode(Body(v: WireProtocol.version, event: event)))
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return obj?["push"] as? String ?? "server"
    }

    struct Device: Identifiable, Hashable, Sendable {
        var id: String
        var name: String
        var createdAt: Date
        var lastSeen: Date?
        var apnsToken: String?
        var apnsEnv: String?
        /// "app" (iPhone) or "web" (browser session of the web app).
        var kind: String = "app"
        /// How it got in: "code" (6 digits), "qr" (approved in the app), "magic" (magic link).
        var via: String = "code"
        var ip: String?
        /// Name of the device that approved the QR login or created the magic link.
        var approvedBy: String?

        var isBrowser: Bool { kind == "web" }

        /// "Browser · per QR-Code bestätigt von …" etc. – the same wording as the web app's session list.
        var originText: String {
            let by = approvedBy.map { " von \($0)" } ?? ""
            switch (kind, via) {
            case ("web", "qr"): return "Browser · per QR-Code bestätigt\(by)"
            case ("web", "magic"): return "Browser · per Magic-Link\(by)"
            case ("web", _): return "Browser"
            default: return "iPhone · eingerichtet per Code"
            }
        }
    }

    /// An open (unused, not expired) magic link of the web app.
    struct MagicLink: Identifiable, Hashable, Sendable {
        var id: String
        var created: Date
        var expiresAt: Date
        var createdBy: String?
    }

    func devices() async throws -> [Device] {
        try await sessions().devices
    }

    /// Active iPhones and browsers plus the open magic links (an older relay sends no links).
    func sessions() async throws -> (devices: [Device], links: [MagicLink]) {
        let r = try await json("GET", "api/agent/devices")
        func date(_ v: Any?) -> Date? { (v as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } }
        let devices: [Device] = ((r["devices"] as? [[String: Any]]) ?? []).compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            return Device(id: id, name: d["name"] as? String ?? "iPhone",
                          createdAt: date(d["createdAt"]) ?? Date(timeIntervalSince1970: 0),
                          lastSeen: date(d["lastSeen"]),
                          apnsToken: d["apnsToken"] as? String, apnsEnv: d["apnsEnv"] as? String,
                          kind: d["kind"] as? String ?? "app", via: d["via"] as? String ?? "code", ip: d["ip"] as? String,
                          approvedBy: d["approvedBy"] as? String)
        }
        let links: [MagicLink] = ((r["links"] as? [[String: Any]]) ?? []).compactMap { l in
            guard let id = l["id"] as? String, let created = date(l["created"]), let expires = date(l["expiresAt"]) else { return nil }
            return MagicLink(id: id, created: created, expiresAt: expires, createdBy: l["createdBy"] as? String)
        }
        return (devices, links)
    }

    func revoke(magicLinkID: String) async throws {
        _ = try await json("POST", "api/agent/magic/\(magicLinkID)/revoke", [:])
    }

    func deviceCode() async throws -> (code: String, expires: Date) {
        let r = try await json("POST", "api/agent/device-codes", [:])
        guard let code = r["code"] as? String else { throw APIError.http(200, "no_code") }
        return (code, Date(timeIntervalSince1970: (r["expiresAt"] as? Double ?? 0) / 1000))
    }

    func revoke(deviceID: String) async throws {
        _ = try await json("POST", "api/agent/devices/\(deviceID)/revoke", [:])
    }

    func unpair() async throws {
        _ = try await json("POST", "api/agent/unpair", [:])
    }
}
