import Foundation
import Testing

/// A throw-away relay: builds the web package with a test configuration, installs it with install.php into a
/// temporary docroot and runs `php -S` on it (a local PHP, e.g. from Homebrew, is used for tests only, never for builds).
final class RelayServer {
    let root: URL
    let port: UInt16
    let process = Process()
    let password = "test-passwort-1234"
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var dataPath: URL { root.appendingPathComponent("data") }

    static var sourceRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    static func phpBinary() throws -> URL {
        let cfg = sourceRoot.appendingPathComponent("Config/Config.json")
        if let data = try? Data(contentsOf: cfg),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = (obj["test"] as? [String: Any])?["php"] as? String, FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        for p in ["/opt/homebrew/bin/php", "/usr/local/bin/php"] where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        throw RelayError.noPHP
    }

    enum RelayError: Error { case noPHP, failed(String) }

    init(longPollSeconds: Int = 3, agentOfflineAfterSeconds: Int = 8, probePickupSeconds: Int = 5) throws {
        let php = try Self.phpBinary()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("videoloader-relay-\(UUID().uuidString)")
        let fm = FileManager.default
        for d in ["cfg", "install", "docroot", "shared-errors/out-of-service"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Data("<!doctype html><title>Out of service</title>\n".utf8)
            .write(to: root.appendingPathComponent("shared-errors/out-of-service/index.html"))
        port = UInt16.random(in: 20000...40000)

        // .p8 test key and password hash
        try Self.run("/usr/bin/openssl", ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256",
                                         "-out", root.appendingPathComponent("cfg/AuthKey_TESTKEY123.p8").path])
        let hash = try Self.run(php.path, ["-r", #"$s=random_bytes(16);echo "pbkdf2-sha256\$600000\$".base64_encode($s)."\$".base64_encode(hash_pbkdf2("sha256",$argv[1],$s,600000,32,true));"#, password])
        let config: [String: Any] = [
            "shared": ["baseURL": "http://127.0.0.1:\(port)", "longPollSeconds": longPollSeconds],
            "mac": ["toolUpdateCheckHours": 24],
            "ios": [String: Any](),
            "web": [
                "docRoot": root.appendingPathComponent("docroot").path, "dataPath": dataPath.path, "adminPasswordHash": hash,
                "agentOfflineAfterSeconds": agentOfflineAfterSeconds, "deviceCodeMinutes": 5, "webSessionDays": 30, "webLoginSeconds": 120, "magicLinkHours": 24, "backgroundImage": "/app/background.jpg", "probePickupSeconds": probePickupSeconds,
                "probeResultSeconds": 30, "loginMaxAttempts": 3, "loginBackoffSeconds": 2, "loginBackoffMaxSeconds": 8,
                "errorPages": ["path": root.appendingPathComponent("shared-errors").path, "page": "out-of-service"],
                "apns": ["teamID": "TESTTEAM12", "keyID": "TESTKEY123", "topic": "com.example.videoloader.ios", "keyFile": "AuthKey_TESTKEY123.p8"],
                "phpIni": ["max_execution_time": "60"],
            ],
        ]
        let cfgFile = root.appendingPathComponent("cfg/Config.json")
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted]).write(to: cfgFile)
        let pkg = root.appendingPathComponent("install/videoloader-2026-01-01-0000")
        try Self.run("/bin/zsh", [Self.sourceRoot.appendingPathComponent("Web/build.sh").path, "web"],
                     env: ["VIDEOLOADER_CONFIG": cfgFile.path, "VIDEOLOADER_WEB_OUT": pkg.path, "SRCROOT": Self.sourceRoot.path])
        try Self.run(php.path, [pkg.appendingPathComponent("install.php").path])

        let docroot = root.appendingPathComponent("docroot")
        process.executableURL = php
        process.arguments = ["-S", "127.0.0.1:\(port)", "-t", docroot.path, docroot.appendingPathComponent("index.php").path]
        var env = ProcessInfo.processInfo.environment
        env["PHP_CLI_SERVER_WORKERS"] = "8"
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let (d, _) = try? Self.syncGet(baseURL), String(decoding: d, as: UTF8.self).contains("<title>Video Loader</title>") { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw RelayError.failed("php -S does not answer")
    }

    deinit {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: root)
    }

    /// Test switch for the APNs fallback.
    func setNoHTTP2(_ on: Bool) {
        let f = dataPath.appendingPathComponent("test-no-http2")
        if on { FileManager.default.createFile(atPath: f.path, contents: Data()) } else { try? FileManager.default.removeItem(at: f) }
    }

    @discardableResult
    static func run(_ exe: String, _ args: [String], env: [String: String] = [:]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        env.forEach { e[$0.key] = $0.value }
        p.environment = e
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let er = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw RelayError.failed("\(exe) \(args.first ?? ""): \(String(decoding: er, as: UTF8.self))")
        }
        return String(decoding: o, as: UTF8.self)
    }

    static func syncGet(_ url: URL) throws -> (Data, Int) {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data, Int)?
        URLSession.shared.dataTask(with: url) { d, r, _ in
            if let d { result = (d, (r as? HTTPURLResponse)?.statusCode ?? 0) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2)
        guard let result else { throw RelayError.failed("no answer") }
        return result
    }
}
