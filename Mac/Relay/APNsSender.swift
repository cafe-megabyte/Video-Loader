import CryptoKit
import Foundation
import VideoLoaderKit

/// APNs key from the pairing answer (stored in the keychain).
nonisolated struct APNsKey: Codable, Sendable, Equatable {
    var p8: String
    var keyID: String
    var teamID: String
    var topic: String
}

/// Fallback when the relay's curl has no HTTP/2: the Server-Mac signs and sends the push itself (Plan.md, "APNs").
nonisolated struct APNsSender: Sendable {
    let key: APNsKey
    var session: URLSession = .shared

    enum SendError: Error { case badKey }

    /// JWT ES256 (header kid, claims iss + iat).
    func jwt(now: Date = Date()) throws -> String {
        guard let pk = try? P256.Signing.PrivateKey(pemRepresentation: key.p8) else { throw SendError.badKey }
        func b64url(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(Data(#"{"alg":"ES256","kid":"\#(key.keyID)"}"#.utf8))
        let claims = b64url(Data(#"{"iss":"\#(key.teamID)","iat":\#(Int(now.timeIntervalSince1970))}"#.utf8))
        let input = "\(header).\(claims)"
        let sig = try pk.signature(for: Data(input.utf8))
        return "\(input).\(b64url(sig.rawRepresentation))"
    }

    /// Returns tokens APNs rejected as gone (410 / BadDeviceToken).
    func send(_ event: JobEvent, to devices: [AgentAPI.Device]) async -> [String] {
        guard let token = try? jwt() else { return [] }
        let payload: [String: Any] = ["aps": ["alert": ["title": event.notificationTitle, "body": event.notificationBody], "sound": "default"],
                                      "jobId": event.jobID.uuidString]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return [] }
        var gone: [String] = []
        for d in devices {
            guard let deviceToken = d.apnsToken else { continue }
            let host = d.apnsEnv == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
            var req = URLRequest(url: URL(string: "https://\(host)/3/device/\(deviceToken)")!)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("bearer \(token)", forHTTPHeaderField: "authorization")
            req.setValue(key.topic, forHTTPHeaderField: "apns-topic")
            req.setValue("alert", forHTTPHeaderField: "apns-push-type")
            req.setValue("10", forHTTPHeaderField: "apns-priority")
            guard let (data, resp) = try? await session.data(for: req) else { continue }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let reason = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["reason"] as? String
            if code == 410 || reason == "BadDeviceToken" || reason == "Unregistered" { gone.append(deviceToken) }
        }
        return gone
    }
}
