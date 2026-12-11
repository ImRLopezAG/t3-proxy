import Foundation
import Darwin

public enum PeerRemote: Sendable { case none, cliproxyapi, t3Connectors }

/// Pure argv builders. Every ssh invocation against a peer goes through here; no secret ever appears in argv.
public enum PeerSSH {
    static let hardening = ["BatchMode=yes", "StrictHostKeyChecking=yes", "ConnectTimeout=5",
                            "ServerAliveInterval=15", "ServerAliveCountMax=2", "ExitOnForwardFailure=yes"]
    private static func options(_ extra: [String] = []) -> [String] { (hardening + extra).flatMap { ["-o", $0] } }
    private static func destination(_ peer: Peer) -> String { "\(peer.user)@\(peer.host)" }

    /// `ssh [-tt] <options> [-L p:127.0.0.1:p] user@host '<path>' <fixed tokens>`. Paths are single-quoted for the remote shell.
    public static func command(_ peer: Peer, remote: PeerRemote, arguments: [String], tty: Bool = false, forward: Int? = nil) throws -> [String] {
        try peer.validate()
        guard arguments.allSatisfy(PeerValidation.isSafeArgument) else { throw PeerError.unsafeArgument }
        var words: [String] = []
        switch remote {
        case .none: break
        case .cliproxyapi: words.append("'\(peer.cliproxyapiPath)'")
        case .t3Connectors: words.append("'\(peer.t3ConnectorsPath)'")
        }
        var argv = tty ? ["-tt"] : []
        argv += options()
        if let port = forward {
            guard HubPort.isValid(port) else { throw PeerError.invalidPort }
            argv += ["-L", "\(port):127.0.0.1:\(port)"]
        }
        return argv + [destination(peer), (words + arguments).joined(separator: " ")]
    }

    /// Long-lived forward from a 0700-directory Unix socket to the peer hub's loopback port.
    public static func tunnel(_ peer: Peer, socketPath: String) throws -> [String] {
        try peer.validate()
        guard PeerValidation.isSafeSocketPath(socketPath) else { throw PeerError.unsafePath }
        return ["-N"] + options(["StreamLocalBindMask=0177", "StreamLocalBindUnlink=yes"])
            + ["-L", "\(socketPath):127.0.0.1:\(peer.peerHubPort)", destination(peer)]
    }
}

public enum PeerSSHStream: Sendable { case stdout, stderr }

public struct PeerSSHResult: Sendable {
    public var status: Int32
    public var stdout: Data, stderr: Data
    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data()) { self.status = status; self.stdout = stdout; self.stderr = stderr }
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// A started long-lived `ssh` process.
public protocol PeerSSHProcess: Sendable {
    func write(_ data: Data)
    func terminate()
}

public protocol PeerSSHRunning: Sendable {
    /// Runs to completion with optional stdin; stdout and stderr are captured. Throws `PeerError.timedOut` after `timeout`.
    func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult
    /// Starts a streaming or long-lived process. `line` gets each complete output line (partial lines flush at EOF),
    /// and `exit` fires once, after the process has ended and its output has been delivered.
    func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void,
               exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess
}

public enum PeerConnectionResult: Equatable, Sendable {
    case reachable(version: String), sshRefused, hostKeyUnknown, peerT3Missing, unreachable(String)
}

public enum PeerConnectionTest {
    /// `ssh … true`, then `'<t3ConnectorsPath>' peer-version`, mapped to plain-language categories.
    public static func run(_ peer: Peer, runner: any PeerSSHRunning, timeout: TimeInterval = 15) async -> PeerConnectionResult {
        do {
            let first = try await runner.run(PeerSSH.command(peer, remote: .none, arguments: ["true"]), stdin: nil, timeout: timeout)
            guard first.status == 0 else { return classify(first) }
            let second = try await runner.run(PeerSSH.command(peer, remote: .t3Connectors, arguments: ["peer-version"]), stdin: nil, timeout: timeout)
            let text = (second.stdoutText + second.stderrText).lowercased()
            if second.status == 0 { return .reachable(version: second.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if second.status == 127 || text.contains("unknown command") || text.contains("not found") || text.contains("no such file") { return .peerT3Missing }
            return classify(second)
        } catch PeerError.timedOut {
            return .unreachable("The peer did not answer in time.")
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    static func classify(_ result: PeerSSHResult) -> PeerConnectionResult {
        let text = result.stderrText.lowercased()
        if text.contains("host key verification failed") || text.contains("remote host identification has changed") { return .hostKeyUnknown }
        if text.contains("permission denied") || text.contains("connection refused") { return .sshRefused }
        if text.contains("timed out") || text.contains("no route") || text.contains("could not resolve") { return .unreachable("The peer is not reachable.") }
        return .unreachable("ssh exited with status \(result.status).")
    }
}

/// Runs the real `/usr/bin/ssh` with Foundation `Process`. This trusts the system's ssh; it is not a sandbox.
public struct SystemPeerSSHRunner: PeerSSHRunning {
    public init() {}

    // Resolve and validate before EVERY launch.
    static func validatedExecutable(_ path: String = "/usr/bin/ssh", root: String = "/usr/bin") throws -> String {
        let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        guard canonical.hasPrefix(root + "/") else { throw PeerError.unsafeExecutable }
        var info = stat()
        guard lstat(canonical, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == 0 || info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { throw PeerError.unsafeExecutable }
        var parent = URL(fileURLWithPath: canonical).deletingLastPathComponent()
        while true {
            guard stat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o002 == 0 else { throw PeerError.unsafeExecutable }
            if parent.path == "/" { break }
            parent.deleteLastPathComponent()
        }
        return canonical
    }

    public func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult {
        try await execute(try Self.validatedExecutable(), arguments, stdin: stdin, timeout: timeout)
    }

    public func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void,
                      exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess {
        try spawn(try Self.validatedExecutable(), arguments, line: line, exit: exit)
    }

    // Separate from validation so the real pipe/process lifecycle is exercised with harmless fixtures.
    func execute(_ executable: String, _ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult {
        let io = PeerProcessIO(executable, arguments, capture: true, line: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                io.onExit = { status, out, err, timedOut in
                    if timedOut { continuation.resume(throwing: PeerError.timedOut) }
                    else { continuation.resume(returning: PeerSSHResult(status: status, stdout: out, stderr: err)) }
                }
                do { try io.start(timeout: timeout) } catch { continuation.resume(throwing: PeerError.launch); return }
                if let stdin { io.write(stdin) }
                io.closeStdin()
                if Task.isCancelled { io.terminate() }
            }
        } onCancel: { io.terminate() }
    }

    func spawn(_ executable: String, _ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void,
               exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess {
        let io = PeerProcessIO(executable, arguments, capture: false, line: line)
        io.onExit = { status, _, _, _ in exit(status) }
        do { try io.start(timeout: nil) } catch { throw PeerError.launch }
        return io
    }
}

/// One `Process` with piped stdio. Completion never waits indefinitely for EOF: a descendant may hold the pipes open.
final class PeerProcessIO: PeerSSHProcess, @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private let stdinPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
    private let writeQueue = DispatchQueue(label: "T3Proxy.PeerSSH.stdin")
    private let capture: Bool
    private let line: (@Sendable (PeerSSHStream, String) -> Void)?
    private var partial: [PeerSSHStream: Data] = [.stdout: Data(), .stderr: Data()]
    private var captured: [PeerSSHStream: Data] = [.stdout: Data(), .stderr: Data()]
    private var eof = Set<PeerSSHStream>()
    private var status: Int32?
    private var finished = false, timedOut = false, running = false
    var onExit: (@Sendable (Int32, Data, Data, Bool) -> Void)?

    init(_ executable: String, _ arguments: [String], capture: Bool, line: (@Sendable (PeerSSHStream, String) -> Void)?) {
        self.capture = capture; self.line = line
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        var env = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory()]
        if let sock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] { env["SSH_AUTH_SOCK"] = sock }
        process.environment = env
        process.standardInput = stdinPipe; process.standardOutput = outPipe; process.standardError = errPipe
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func start(timeout: TimeInterval?) throws {
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in self?.receive(.stdout, h.availableData) }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in self?.receive(.stderr, h.availableData) }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            lock.lock(); status = p.terminationStatus; let complete = eof.count == 2; lock.unlock()
            if complete { finish() } else { DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { self.finish() } }
        }
        do { try process.run() } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil; errPipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        lock.lock(); running = true; lock.unlock()
        // The parent's copies of the child's ends must close or EOF never arrives.
        try? outPipe.fileHandleForWriting.close(); try? errPipe.fileHandleForWriting.close(); try? stdinPipe.fileHandleForReading.close()
        if let timeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                lock.lock(); let live = !finished; if live { timedOut = true }; lock.unlock()
                if live { terminate() }
            }
        }
    }

    func write(_ data: Data) {
        writeQueue.async { [stdinPipe] in try? stdinPipe.fileHandleForWriting.write(contentsOf: data) }
    }
    func closeStdin() { writeQueue.async { [stdinPipe] in try? stdinPipe.fileHandleForWriting.close() } }

    func terminate() {
        lock.lock(); let live = running && !finished; lock.unlock()
        if live, process.isRunning { process.terminate() }
    }

    private func receive(_ stream: PeerSSHStream, _ data: Data) {
        var lines: [String] = []
        lock.lock()
        if data.isEmpty {
            eof.insert(stream)
            (stream == .stdout ? outPipe : errPipe).fileHandleForReading.readabilityHandler = nil
            if line != nil, !partial[stream]!.isEmpty { lines = [String(decoding: partial[stream]!, as: UTF8.self)]; partial[stream] = Data() }
        } else {
            if capture { captured[stream]!.append(data) }
            if line != nil { lines = Self.complete(&partial[stream]!, appending: data) }
        }
        let done = eof.count == 2 && status != nil
        lock.unlock()
        for text in lines { line?(stream, text) }
        if done { finish() }
    }

    private static func complete(_ buffer: inout Data, appending data: Data) -> [String] {
        buffer.append(data)
        var out: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            out.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
            buffer = Data(buffer[buffer.index(after: newline)...])
        }
        return out
    }

    private func finish() {
        var tail: [(PeerSSHStream, String)] = []
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        outPipe.fileHandleForReading.readabilityHandler = nil; errPipe.fileHandleForReading.readabilityHandler = nil
        if line != nil { for s in [PeerSSHStream.stdout, .stderr] where !partial[s]!.isEmpty { tail.append((s, String(decoding: partial[s]!, as: UTF8.self))); partial[s] = Data() } }
        let result = (status ?? -1, captured[.stdout]!, captured[.stderr]!, timedOut)
        lock.unlock()
        for (stream, text) in tail { line?(stream, text) }
        closeStdin()
        onExit?(result.0, result.1, result.2, result.3)
        onExit = nil
    }
}
