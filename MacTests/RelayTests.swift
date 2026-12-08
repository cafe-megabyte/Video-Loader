import CryptoKit
import Foundation
import Testing
import VideoLoaderKit

/// End to end against a real local relay (install.php + php -S): Server-Mac pairing, replacement, iPhone codes,
/// probe round trip, commands, state, revocation, offline detection and the APNs fallback switch.
@Suite("Relay end to end", .serialized)
struct RelayTests {
    let server: RelayServer

    init() throws {
        server = try RelayServer()
    }

    private func pairDevice(_ agent: AgentAPI, name: String = "iPhone von Test") async throws -> RelayClient {
        let code = try await agent.deviceCode()
        let answer = try await RelayClient(baseURL: server.baseURL, token: nil).claim(code: code.code, deviceID: UUID().uuidString, name: name)
        return RelayClient(baseURL: server.baseURL, token: answer.token)
    }

    private func snapshot(_ name: String, version: Int, jobs: [Job] = []) -> Snapshot {
        Snapshot(version: version, masterID: name, masterName: name, jobs: jobs,
                 settings: MasterSettings(baseFolder: "/D", shareURL: nil, maxConcurrent: 3, languageOrder: AudioLanguage.defaultOrder, socketTimeout: 30),
                 tools: ToolVersions(ytdlp: "2026.11.23"))
    }

    @Test("Pairing, device code, probe, start, state")
    func fullRoundTrip() async throws {
        let claim = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "A", macName: "Mac A")
        #expect(claim.replacedName == nil)
        #expect(claim.apns?.keyID == "TESTKEY123")
        #expect(claim.apns?.p8.contains("PRIVATE KEY") == true)
        let agent = AgentAPI(baseURL: server.baseURL, token: claim.token)
        let phone = try await pairDevice(agent)

        // State: empty first, then the snapshot (an empty ToolVersions object must survive the relay).
        try await agent.postState(snapshot("Mac A", version: 5))
        let s = try await phone.state(since: -1, wait: 0)
        #expect(s.version == 5)
        #expect(s.snapshot?.masterName == "Mac A")
        #expect(s.agent?.name == "Mac A")
        #expect(s.agent?.online == true)
        var empty = snapshot("Mac A", version: 6)
        empty.tools = ToolVersions()
        try await agent.postState(empty)
        #expect(try await phone.state(since: 5, wait: 0).snapshot?.tools == ToolVersions())

        // Probe: iPhone → relay → agent → result back.
        let probeTask = Task { try await phone.probe(url: "https://example.com/v", alt: true, wait: 2) }
        var commands: [AgentAPI.RelayCommand] = []
        for _ in 0..<10 where commands.isEmpty { commands = try await agent.commands(wait: 1) }
        let probeCmd = try #require(commands.first)
        #expect(probeCmd.command.kind == .probe)
        #expect(probeCmd.command.url == "https://example.com/v")
        #expect(probeCmd.command.alt == true)
        let result = ProbeResult(kind: .video, url: "https://example.com/v", title: "T", duration: 1, thumbnailURL: nil,
                                 formats: [Format(id: "18", ext: "mp4", kind: .combined, vcodec: "avc1", acodec: "mp4a.40.2")],
                                 suggestion: .combined("18"), autoStart: true, playlist: nil, useAlternativeVersion: true)
        try await agent.probeResult(id: probeCmd.id, result: CommandResult(ok: true, probe: result))
        let got = try await probeTask.value
        #expect(got == result)

        // Start, cancel, retry, clear arrive in order; the origin is the device name the relay knows.
        try await phone.start(StartRequest.from(probe: got, choice: got.suggestion, wholePlaylist: false, origin: Origin(kind: .device, name: "egal")))
        let jobID = UUID()
        try await phone.cancel(jobID: jobID)
        try await phone.retry(jobID: jobID, alt: false, choice: .combined("18"), formats: got.formats)
        try await phone.clear()
        let next = try await agent.commands(wait: 1)
        #expect(next.map(\.command.kind) == [.start, .cancel, .retry, .clear])
        #expect(next[0].command.start?.origin == Origin(kind: .device, name: "iPhone von Test"))
        #expect(next[0].command.start?.choice == .combined("18"))
        #expect(next[1].command.jobID == jobID)
        #expect(next[2].command.choice == .combined("18"))
    }

    @Test("Replacement: old Server-Mac gets agent_replaced, iPhone stays set up")
    func replacement() async throws {
        let a = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "A", macName: "Mac A")
        let agentA = AgentAPI(baseURL: server.baseURL, token: a.token)
        let phone = try await pairDevice(agentA)
        try await agentA.postState(snapshot("Mac A", version: 3))
        let b = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "B", macName: "Mac B")
        #expect(b.replacedName == "Mac A")
        await #expect(throws: AgentAPI.APIError.self) { _ = try await agentA.commands(wait: 0) }
        do {
            _ = try await agentA.commands(wait: 0)
        } catch AgentAPI.APIError.replaced(let name, _) {
            #expect(name == "Mac B")
        }
        // The snapshot was emptied; the iPhone still works and sees Mac B.
        let s = try await phone.state(since: 3, wait: 0)
        #expect(s.snapshot == nil)
        #expect(s.agent?.name == "Mac B")
    }

    @Test("Wrong password → backoff; device code only once")
    func throttlingAndCodes() async throws {
        let api = AgentAPI(baseURL: server.baseURL, token: nil)
        for _ in 0..<3 {
            await #expect(throws: AgentAPI.APIError.self) { _ = try await api.claim(password: "falsch", macID: "X", macName: "X") }
        }
        do {
            _ = try await api.claim(password: server.password, macID: "X", macName: "X")
            Issue.record("must wait")
        } catch AgentAPI.APIError.wait(let s) {
            #expect(s > 0)
        }
        try await Task.sleep(for: .seconds(3))
        let c = try await api.claim(password: server.password, macID: "X", macName: "X")
        let agent = AgentAPI(baseURL: server.baseURL, token: c.token)
        let code = try await agent.deviceCode()
        let client = RelayClient(baseURL: server.baseURL, token: nil)
        _ = try await client.claim(code: code.code, deviceID: "D1", name: "A")
        await #expect(throws: RelayClient.RelayError.codeExpired) { _ = try await client.claim(code: code.code, deviceID: "D2", name: "B") }
    }

    @Test("Remove device → device_revoked; Server-Mac offline → agent_offline")
    func revokeAndOffline() async throws {
        let c = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "A", macName: "Mac A")
        let agent = AgentAPI(baseURL: server.baseURL, token: c.token)
        let phone = try await pairDevice(agent, name: "Weg")
        let other = try await pairDevice(agent, name: "Bleibt")
        let devices = try await agent.devices()
        #expect(devices.map(\.name).sorted() == ["Bleibt", "Weg"])
        try await agent.revoke(deviceID: try #require(devices.first { $0.name == "Weg" }).id)
        await #expect(throws: RelayClient.RelayError.deviceRevoked) { _ = try await phone.state(since: 0, wait: 0) }
        // Not seen for longer than agentOfflineAfterSeconds (8 s) → probe answers at once.
        try await Task.sleep(for: .seconds(9))
        do {
            _ = try await other.probe(url: "https://example.com/x", alt: false)
            Issue.record("must be offline")
        } catch RelayClient.RelayError.agentOffline(let name) {
            #expect(name == "Mac A")
        }
    }

    @Test("Pickup deadline: probe not picked up → agent_offline")
    func probePickupDeadline() async throws {
        let c = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "A", macName: "Mac A")
        let agent = AgentAPI(baseURL: server.baseURL, token: c.token)
        let phone = try await pairDevice(agent)
        await #expect(throws: RelayClient.RelayError.self) { _ = try await phone.probe(url: "https://example.com/y", alt: false, wait: 2) }
    }

    @Test("APNs fallback: without HTTP/2 the relay answers push: mac")
    func pushFallback() async throws {
        let c = try await AgentAPI(baseURL: server.baseURL, token: nil).claim(password: server.password, macID: "A", macName: "Mac A")
        let agent = AgentAPI(baseURL: server.baseURL, token: c.token)
        let event = JobEvent(jobID: UUID(), title: "T", state: .finished, message: nil, origin: Origin(kind: .mac, name: "A"))
        server.setNoHTTP2(true)
        #expect(try await agent.postEvent(event) == "mac")
        server.setNoHTTP2(false)
        // The Mac signs the APNs JWT itself with the key from the pairing answer.
        let key = try #require(c.apns)
        let jwt = try APNsSender(key: key).jwt()
        let parts = jwt.split(separator: ".").map(String.init)
        #expect(parts.count == 3)
        let pk = try P256.Signing.PrivateKey(pemRepresentation: key.p8)
        func unb64(_ s: String) -> Data {
            var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while t.count % 4 != 0 { t += "=" }
            return Data(base64Encoded: t)!
        }
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: unb64(parts[2]))
        #expect(pk.publicKey.isValidSignature(sig, for: Data("\(parts[0]).\(parts[1])".utf8)))
        #expect(String(decoding: unb64(parts[0]), as: UTF8.self).contains("TESTKEY123"))
    }
}
