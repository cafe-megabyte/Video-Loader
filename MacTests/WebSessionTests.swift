import CoreGraphics
import Foundation
import ImageIO
import Testing
import VideoLoaderKit

/// Web app sessions against a real local relay: QR login approved by a device (Ja/Nein), magic links, the
/// session list, ending sessions, logging out, CSRF protection and the delivery of the web app itself.
@Suite("Relay: web app sessions", .serialized)
struct WebSessionTests {
    let server: RelayServer

    init() throws {
        server = try RelayServer(longPollSeconds: 10, agentOfflineAfterSeconds: 20)
    }

    /// A browser without cookie handling of its own: keeps vl_session by hand, so every header stays visible.
    final class Browser: @unchecked Sendable {
        let base: URL
        var cookie: String?
        let session: URLSession

        init(base: URL) {
            self.base = base
            let c = URLSessionConfiguration.ephemeral
            c.httpShouldSetCookies = false
            c.httpCookieAcceptPolicy = .never
            session = URLSession(configuration: c)
        }

        struct Answer {
            let status: Int
            let json: [String: Any]
            let headers: [String: String]
            let body: String
            var error: String? { json["error"] as? String }
        }

        @discardableResult
        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, header: Bool = true, origin: String? = nil,
                  userAgent: String? = nil) async throws -> Answer {
            var req = URLRequest(url: URL(string: base.absoluteString + "/" + path)!)
            req.httpMethod = method
            if header { req.setValue("1", forHTTPHeaderField: "X-VideoLoader") }
            if let origin { req.setValue(origin, forHTTPHeaderField: "Origin") }
            if let userAgent { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
            if let cookie { req.setValue("vl_session=\(cookie)", forHTTPHeaderField: "Cookie") }
            if let body {
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await session.data(for: req)
            let http = response as! HTTPURLResponse
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
            if let set = headers["set-cookie"], let m = set.firstMatch(of: /vl_session=([^;]*)/) {
                let value = String(m.1)
                cookie = value.isEmpty || value == "deleted" ? nil : value
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return Answer(status: http.statusCode, json: json, headers: headers, body: String(decoding: data, as: UTF8.self))
        }
    }

    /// Alpha (0…255) of one pixel, y from the top.
    static func alpha(_ image: CGImage, x: Int, y: Int) -> UInt8 {
        var rgba = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return rgba[3]
    }

    private func setUp() async throws -> (AgentAPI, RelayClient) {
        let claim = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "A", macName: "Mac A")
        let agent = AgentAPI(baseURL: server.baseURL, token: claim.token)
        let code = try await agent.deviceCode()
        let answer = try await RelayClient(baseURL: server.baseURL, token: nil).claim(code: code.code, deviceID: "phone", name: "iPhone von Test")
        return (agent, RelayClient(baseURL: server.baseURL, token: answer.token))
    }

    private func qrLogin(_ browser: Browser, phone: RelayClient, name: String = "Safari auf Mac") async throws -> String {
        let start = try await browser.call("POST", "api/web/login", ["name": name])
        let code = try #require(start.json["code"] as? String)
        let secret = try #require(start.json["secret"] as? String)
        #expect(start.json["link"] as? String == "videoloader://web-login?c=\(code)")
        try await phone.answerWebLogin(code: code, approve: true)
        let poll = try await browser.call("POST", "api/web/login/poll", ["code": code, "secret": secret])
        #expect(poll.json["status"] as? String == "ok")
        return code
    }

    @Test("QR login: yes/no in the app, cookie, CSRF protection, logout")
    func qrLoginFlow() async throws {
        let (agent, phone) = try await setUp()
        let browser = Browser(base: server.baseURL)

        // CSRF: our header is required, a foreign Origin is refused.
        #expect(try await browser.call("POST", "api/web/login", ["name": "x"], header: false).error == "missing_header")
        #expect(try await browser.call("POST", "api/web/login", ["name": "x"], origin: "https://evil.example").error == "bad_origin")

        let start = try await browser.call("POST", "api/web/login", ["name": "Safari auf Mac"], origin: server.baseURL.absoluteString)
        let code = try #require(start.json["code"] as? String)
        let secret = try #require(start.json["secret"] as? String)
        // Only the browser knows the secret; the app sees name and IP.
        #expect(try await browser.call("POST", "api/web/login/poll", ["code": code, "secret": "falsch-falsch-falsch-falsch"]).error == "unknown_login")
        let info = try await phone.webLogin(code: code)
        #expect(info.name == "Safari auf Mac")
        #expect(info.ip == "127.0.0.1")
        #expect(try await browser.call("POST", "api/web/login/poll", ["code": code, "secret": secret]).json["status"] as? String == "pending")
        try await phone.answerWebLogin(code: code, approve: true)
        await #expect(throws: RelayClient.RelayError.webLoginAnswered) { try await phone.answerWebLogin(code: code, approve: false) }
        let ok = try await browser.call("POST", "api/web/login/poll", ["code": code, "secret": secret])
        #expect(ok.json["status"] as? String == "ok")
        let setCookie = try #require(ok.headers["set-cookie"])
        #expect(setCookie.contains("HttpOnly") && setCookie.contains("SameSite=Strict") && setCookie.contains("path=/"))
        #expect(browser.cookie != nil)
        // The approval is used up.
        #expect(try await browser.call("POST", "api/web/login/poll", ["code": code, "secret": secret]).json["status"] as? String == "expired")

        // The cookie works like a device token – only with our header, and never as a bearer token.
        #expect(try await browser.call("GET", "api/web/me", header: false).error == "missing_header")
        let me = try await browser.call("GET", "api/web/me")
        #expect(me.json["kind"] as? String == "web")
        #expect(me.json["via"] as? String == "qr")
        await #expect(throws: RelayClient.RelayError.deviceRevoked) {
            _ = try await RelayClient(baseURL: server.baseURL, token: browser.cookie).state(since: -1, wait: 0)
        }
        try await agent.postState(Snapshot(version: 3, masterID: "A", masterName: "Mac A", jobs: [],
                                           settings: MasterSettings(baseFolder: "/D", shareURL: nil, maxConcurrent: 1, languageOrder: [], socketTimeout: 30),
                                           tools: ToolVersions()))
        #expect(try await browser.call("GET", "api/state?since=-1&wait=0").json["version"] as? Int == 3)
        let devices = try await agent.devices()
        let web = try #require(devices.first { $0.isBrowser })
        #expect(web.name == "Safari auf Mac" && web.via == "qr")
        #expect(devices.contains { !$0.isBrowser && $0.via == "code" })

        // "Nein" in the app.
        let denied = try await browser.call("POST", "api/web/login", ["name": "Fremder Browser"])
        let dCode = try #require(denied.json["code"] as? String)
        try await phone.answerWebLogin(code: dCode, approve: false)
        #expect(try await browser.call("POST", "api/web/login/poll", ["code": dCode, "secret": denied.json["secret"] as! String]).json["status"] as? String == "denied")
        await #expect(throws: RelayClient.RelayError.webLoginGone) { _ = try await phone.webLogin(code: "AAAAAAAAAAAAAAAAAAAAAA") }

        // Logging out ends the session and clears the browser.
        let out = try await browser.call("POST", "api/web/logout", [:])
        #expect(out.headers["clear-site-data"] == "\"cache\", \"storage\"")
        #expect(browser.cookie == nil)
        #expect(!(try await agent.devices()).contains { $0.isBrowser })
    }

    @Test("Magic link: single use, revocable; list and end sessions")
    func magicLinksAndSessions() async throws {
        let (_, phone) = try await setUp()
        let first = Browser(base: server.baseURL)
        _ = try await qrLogin(first, phone: phone)

        // The browser creates a link; the token sits in the fragment.
        let link = try await first.call("POST", "api/web/magic", [:])
        let url = try #require(link.json["url"] as? String)
        #expect(url.hasPrefix(server.baseURL.absoluteString + "/#magic="))
        let token = String(url.split(separator: "=").last!)
        let listed = try await first.call("GET", "api/web/sessions")
        #expect((listed.json["links"] as? [[String: Any]])?.count == 1)

        let friend = Browser(base: server.baseURL)
        #expect(try await friend.call("POST", "api/web/magic/redeem", ["token": token, "name": "Firefox auf Windows"]).json["ok"] as? Bool == true)
        #expect(try await friend.call("GET", "api/web/me").json["via"] as? String == "magic")
        let again = Browser(base: server.baseURL)
        #expect(try await again.call("POST", "api/web/magic/redeem", ["token": token, "name": "x"]).error == "link_invalid")

        // A revoked link no longer works.
        let second = try await first.call("POST", "api/web/magic", [:])
        let secondID = try #require(second.json["id"] as? String)
        try await first.call("POST", "api/web/magic/\(secondID)/revoke", [:])
        let secondToken = String((second.json["url"] as! String).split(separator: "=").last!)
        #expect(try await again.call("POST", "api/web/magic/redeem", ["token": secondToken, "name": "x"]).error == "link_invalid")

        // The session list: who, how, approved by whom, which one is "this device".
        let sessions = try #require(try await friend.call("GET", "api/web/sessions").json["sessions"] as? [[String: Any]])
        #expect(sessions.count == 3)
        let me = try #require(sessions.first { $0["current"] as? Bool == true })
        #expect(me["name"] as? String == "Firefox auf Windows")
        #expect(me["approvedBy"] as? String == "Safari auf Mac")
        let qr = try #require(sessions.first { $0["via"] as? String == "qr" })
        #expect(qr["approvedBy"] as? String == "iPhone von Test")
        let app = try #require(sessions.first { $0["kind"] as? String == "app" })

        // Ending sessions: another browser, an iPhone, and one's own (= logging out).
        try await friend.call("POST", "api/devices/\(qr["id"] as! String)/revoke", [:])
        #expect(try await first.call("GET", "api/web/me").error == "device_revoked")
        #expect(first.cookie == nil, "a refused cookie is deleted")
        try await friend.call("POST", "api/devices/\(app["id"] as! String)/revoke", [:])
        await #expect(throws: RelayClient.RelayError.deviceRevoked) { _ = try await phone.state(since: -1, wait: 0) }
        let own = try await friend.call("POST", "api/devices/\(me["id"] as! String)/revoke", [:])
        #expect(own.json["self"] as? Bool == true)
        #expect(own.headers["clear-site-data"] != nil)
        #expect(try await friend.call("GET", "api/web/me").status == 401)
    }

    @Test("iPhone and Server-Mac: session list, magic links, ending sessions, Abmelden")
    func appSessions() async throws {
        let (agent, phone) = try await setUp()
        let browser = Browser(base: server.baseURL)
        _ = try await qrLogin(browser, phone: phone)

        // The iPhone sees the same list as the web app, itself marked as the current device.
        var list = try await phone.sessions()
        #expect(list.sessions.count == 2)
        let me = try #require(list.sessions.first { $0.current })
        #expect(!me.isBrowser && me.name == "iPhone von Test")
        let web = try #require(list.sessions.first { $0.isBrowser })
        #expect(web.approvedBy == "iPhone von Test")
        #expect(web.originText == "Browser · per QR-Code bestätigt von iPhone von Test")

        // Magic link from the iPhone; the Server-Mac sees and withdraws it.
        let link = try await phone.createMagicLink()
        #expect(link.url.absoluteString.contains("/#magic="))
        #expect(try await phone.sessions().links.map(\.id) == [link.id])
        var mac = try await agent.sessions()
        #expect(mac.links.map(\.id) == [link.id])
        #expect(mac.links.first?.createdBy == "iPhone von Test")
        #expect(mac.devices.first { $0.isBrowser }?.approvedBy == "iPhone von Test")
        try await agent.revoke(magicLinkID: link.id)
        #expect(try await agent.sessions().links.isEmpty)
        #expect(try await phone.sessions().links.isEmpty)

        // The iPhone ends the browser's session …
        try await phone.revoke(sessionID: web.id)
        #expect(try await browser.call("GET", "api/web/me").error == "device_revoked")
        list = try await phone.sessions()
        #expect(list.sessions.map(\.id) == [me.id])

        // … and signs itself out.
        try await phone.logout()
        await #expect(throws: RelayClient.RelayError.deviceRevoked) { _ = try await phone.sessions() }
        mac = try await agent.sessions()
        #expect(mac.devices.isEmpty)
    }

    @Test("An ended browser learns it at once, not only after the long poll")
    func revokeEndsLongPoll() async throws {
        let (_, phone) = try await setUp()
        let browser = Browser(base: server.baseURL)
        _ = try await qrLogin(browser, phone: phone)
        let other = Browser(base: server.baseURL)
        _ = try await qrLogin(other, phone: phone, name: "Zweiter")
        let id = try #require(try await browser.call("GET", "api/web/me").json["id"] as? String)
        let version = try #require(try await browser.call("GET", "api/state?since=-1&wait=0").json["version"] as? Int)
        let started = Date()
        let waiting = Task { try await browser.call("GET", "api/state?since=\(version)&wait=10") }
        try await Task.sleep(for: .milliseconds(800))
        try await other.call("POST", "api/devices/\(id)/revoke", [:])
        let answer = try await waiting.value
        #expect(answer.error == "device_revoked")
        #expect(Date().timeIntervalSince(started) < 4)
    }

    @Test("Web app: start page, files, background image, CSP, no access outside app/")
    func delivery() async throws {
        let browser = Browser(base: server.baseURL)
        let index = try await browser.call("GET", "")
        #expect(index.status == 200)
        #expect(index.body.contains("<title>Video Loader</title>"))
        #expect(index.headers["content-security-policy"]?.contains("script-src 'self'") == true)
        for (file, type) in [("app/app.js", "text/javascript"), ("app/app.css", "text/css"), ("app/icon.svg", "image/svg+xml"),
                             ("app/manifest.webmanifest", "application/manifest+json"), ("app/qr.js", "text/javascript")] {
            let r = try await browser.call("GET", file)
            #expect(r.status == 200, "\(file)")
            #expect(r.headers["content-type"]?.hasPrefix(type) == true, "\(file)")
        }
        // Background from web.backgroundImage: build.sh writes it into theme.css, the picture comes from app/.
        let theme = try await browser.call("GET", "app/theme.css")
        #expect(theme.body.contains(#":root { --bg-image: url("/app/background.jpg"); }"#))
        #expect(index.body.contains(#"href="/app/theme.css""#))
        // Home-screen icon for iOS (PNG only) and the PNG icons of the manifest, rendered by build.sh from the app
        // icon: transparent around the artwork (iOS puts it on a light or dark plate), opaque in the middle.
        #expect(index.body.contains(#"<link rel="apple-touch-icon" href="/app/apple-touch-icon.png">"#))
        for (icon, size) in [("apple-touch-icon.png", 180), ("icon-192.png", 192), ("icon-512.png", 512)] {
            let (data, response) = try await URLSession.shared.data(from: server.baseURL.appendingPathComponent("app/\(icon)"))
            #expect((response as? HTTPURLResponse)?.statusCode == 200, "\(icon)")
            #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "image/png", "\(icon)")
            let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            #expect(image.width == size && image.height == size, "\(icon)")
            #expect(Self.alpha(image, x: 2, y: 2) == 0, "\(icon) corner")
            #expect(Self.alpha(image, x: size / 2, y: size / 3) == 255, "\(icon) sphere")
        }
        let manifest = try await browser.call("GET", "app/manifest.webmanifest")
        #expect(manifest.body.contains("/app/icon-512.png") && !manifest.body.contains("icon.svg") && !manifest.body.contains("maskable"))
        #expect(manifest.headers["content-type"] == "application/manifest+json")
        #expect(manifest.headers["vary"] == "User-Agent")
        // Only Safari on the Mac gets the opaque dark icon (it would put the transparent one on a white tile).
        let agents = [
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Safari/605.1.15", true),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36", false),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36 Edg/143.0.0.0", false),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:146.0) Gecko/20100101 Firefox/146.0", false),
            ("Mozilla/5.0 (iPhone; CPU iPhone OS 27_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1", false),
        ]
        for (agent, maskable) in agents {
            let m = try await browser.call("GET", "app/manifest.webmanifest", userAgent: agent)
            let icons = try #require(m.json["icons"] as? [[String: Any]], "\(agent)")
            #expect(icons.contains { $0["purpose"] as? String == "maskable" && $0["src"] as? String == "/app/icon-maskable.png" } == maskable, "\(agent)")
            #expect(icons.contains { $0["src"] as? String == "/app/icon-512.png" }, "\(agent)")
        }
        let (maskData, maskResponse) = try await URLSession.shared.data(from: server.baseURL.appendingPathComponent("app/icon-maskable.png"))
        #expect((maskResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "image/png")
        let mask = try #require(CGImageSourceCreateWithData(maskData as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(mask.width == 1024 && mask.height == 1024)
        #expect(Self.alpha(mask, x: 2, y: 2) == 255, "maskable corner")
        let picture = try await browser.call("GET", "app/background.jpg")
        #expect(picture.status == 200)
        #expect(picture.headers["content-type"] == "image/jpeg")
        #expect(try await browser.call("GET", "app/..%2Fserver%2Fbootstrap.php").status == 404)
        #expect(try await browser.call("GET", "app/missing.js").status == 404)
    }
}
