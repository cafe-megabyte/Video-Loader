import Darwin
import Foundation

/// A child process in its OWN process group (`posix_spawn` with `POSIX_SPAWN_SETPGROUP`), so that signals
/// reach yt-dlp and the ffmpeg it starts (Plan.md, "Cancel"). stdout and stderr are read line by line.
nonisolated final class ChildProcess: @unchecked Sendable {
    enum Stream: Sendable { case stdout, stderr }

    enum SpawnError: Error, LocalizedError {
        case pipe(Int32)
        case spawn(Int32, String)

        var errorDescription: String? {
            switch self {
            case .pipe(let e): return "Pipe fehlgeschlagen: \(String(cString: strerror(e)))"
            case .spawn(let e, let path): return "\(path) startet nicht: \(String(cString: strerror(e)))"
            }
        }
    }

    let pid: pid_t
    /// The process group id (equals the pid of the group leader).
    var pgid: pid_t { pid }

    private let lock = NSLock()
    private var _exited = false
    private var _status: Int32 = 0
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    var hasExited: Bool { lock.withLock { _exited } }

    /// - Parameters:
    ///   - onLine: called on a background thread for every complete line.
    static func spawn(executable: String, arguments: [String], workingDirectory: String? = nil,
                      environment: [String: String] = ChildProcess.defaultEnvironment(),
                      onLine: @escaping @Sendable (Stream, String) -> Void) throws -> ChildProcess {
        var outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else { throw SpawnError.pipe(errno) }
        guard pipe(&errPipe) == 0 else { close(outPipe[0]); close(outPipe[1]); throw SpawnError.pipe(errno) }

        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        if let wd = workingDirectory {
            posix_spawn_file_actions_addchdir(&actions, wd)
        }

        var attr = posix_spawnattr_t(nil as OpaquePointer?)
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        close(outPipe[1])
        close(errPipe[1])
        guard rc == 0 else {
            close(outPipe[0]); close(errPipe[0])
            throw SpawnError.spawn(rc, executable)
        }
        let childPID = pid
        let child = ChildProcess(pid: childPID)
        let group = DispatchGroup()
        for (fd, stream) in [(outPipe[0], Stream.stdout), (errPipe[0], Stream.stderr)] {
            group.enter()
            Thread.detachNewThread {
                ChildProcess.readLines(fd: fd) { onLine(stream, $0) }
                close(fd)
                group.leave()
            }
        }
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(childPID, &status, 0) == -1 && errno == EINTR {}
            group.wait() // all output delivered before the exit is reported
            let code: Int32
            if (status & 0x7f) == 0 { code = (status >> 8) & 0xff } else { code = 128 + (status & 0x7f) }
            child.finish(code)
        }
        return child
    }

    private init(pid: pid_t) {
        self.pid = pid
    }

    private func finish(_ code: Int32) {
        let w: [CheckedContinuation<Int32, Never>] = lock.withLock {
            _exited = true
            _status = code
            defer { waiters = [] }
            return waiters
        }
        w.forEach { $0.resume(returning: code) }
    }

    /// Exit code (128 + signal when killed).
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { c in
            let done: Int32? = lock.withLock {
                if _exited { return _status }
                waiters.append(c)
                return nil
            }
            if let done { c.resume(returning: done) }
        }
    }

    /// Signal to the whole process group.
    func signalGroup(_ sig: Int32) {
        guard !hasExited else { return }
        killpg(pgid, sig)
    }

    private static func readLines(fd: Int32, _ handle: (String) -> Void) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            while let nl = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if !line.isEmpty { handle(String(decoding: line, as: UTF8.self)) }
            }
        }
        if !buffer.isEmpty { handle(String(decoding: buffer, as: UTF8.self)) }
    }

    /// Environment for the tools: the user's environment, but a PATH with system folders only, so that no
    /// Homebrew deno/ffmpeg is picked up.
    static func defaultEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["LANG"] = env["LANG"] ?? "de_DE.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8" // yt-dlp prints English messages, which we parse
        env["PYTHONUNBUFFERED"] = "1"
        env.removeValue(forKey: "PYTHONPATH")
        env.removeValue(forKey: "PYTHONHOME")
        return env
    }

    /// Runs a command to the end and collects its output (analysis, `--version`).
    static func run(executable: String, arguments: [String], workingDirectory: String? = nil) async throws
        -> (status: Int32, stdout: Data, stderr: String) {
        let collector = Collector()
        let child = try spawn(executable: executable, arguments: arguments, workingDirectory: workingDirectory) { stream, line in
            collector.add(stream, line)
        }
        let status = await withTaskCancellationHandler {
            await child.waitForExit()
        } onCancel: {
            child.signalGroup(SIGTERM)
        }
        let (out, err) = collector.result()
        return (status, out, err)
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err: [String] = []
        func add(_ s: Stream, _ line: String) {
            lock.withLock {
                if s == .stdout { out.append(contentsOf: Array(line.utf8)); out.append(0x0A) } else { err.append(line) }
            }
        }
        func result() -> (Data, String) { lock.withLock { (out, err.joined(separator: "\n")) } }
    }
}

/// Path of the executable of a running process (crash recovery: is the old pgid still our yt-dlp?).
nonisolated func executablePath(of pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard n > 0 else { return nil }
    return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}
