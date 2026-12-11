import Foundation
import Testing
@testable import T3ProxyCore

@Suite struct PeersTests {
    func defaults() -> UserDefaults {
        let name = "peers.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!; d.removePersistentDomain(forName: name); return d
    }
    func peer(_ name: String = "Studio", host: String = "100.104.95.70", user: String = "imrlopez") throws -> Peer {
        try Peer(name: name, host: host, user: user)
    }

    @Test func tailscaleHostsAreAcceptedAndEverythingElseRejected() {
        for ok in ["100.104.95.70", "100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ab12:1:2:3:4", "studio.tail1234.ts.net", "Studio.Tail1234.TS.NET"] {
            #expect(PeerValidation.isTailscaleHost(ok), "\(ok)")
        }
        for bad in ["192.168.1.10", "8.8.8.8", "studio.local", "100.63.255.255", "100.128.0.1", "fd7a:115c:a1e1::1", "fd00::1", "ts.net", ".ts.net",
                    "-oProxyCommand=x.ts.net", "a b.ts.net", "evil.ts.net.example.com", "100.104.95.70 ", "", "100.104.95.070", "100.104.95"] {
            #expect(!PeerValidation.isTailscaleHost(bad), "\(bad)")
        }
    }

    @Test func userNamesAreValidated() {
        #expect(PeerValidation.isValidUser("imrlopez"))
        #expect(PeerValidation.isValidUser("_svc.user-1"))
        for bad in ["root;rm", "", "Root", "1abc", "-oFoo", "a b", String(repeating: "a", count: 33)] { #expect(!PeerValidation.isValidUser(bad), "\(bad)") }
    }

    @Test func peerInitRejectsBadHostAndUser() {
        #expect(throws: PeerError.invalidHost) { try Peer(name: "x", host: "192.168.1.10", user: "imrlopez") }
        #expect(throws: PeerError.invalidUser) { try Peer(name: "x", host: "100.104.95.70", user: "root;rm") }
        #expect(throws: PeerError.invalidName) { try Peer(name: "  ", host: "100.104.95.70", user: "imrlopez") }
    }

    @Test func unsafePathsAreRejectedBeforeAnyCommandIsBuilt() throws {
        for bad in ["/opt/homebrew/bin/cli'proxy", "/tmp/$(id)/x", "relative/path", "/a;b", "/a`b`", "/a\nb", "/a\"b"] {
            #expect(!PeerValidation.isSafePath(bad), "\(bad)")
            #expect(throws: PeerError.unsafePath) { try Peer(name: "x", host: "100.104.95.70", user: "imrlopez", t3ConnectorsPath: bad) }
        }
        #expect(PeerValidation.isSafePath("/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors"))
        var p = try peer(); p.t3ConnectorsPath = "/x/$(id)"
        #expect(throws: PeerError.unsafePath) { try PeerSSH.command(p, remote: .t3Connectors, arguments: ["peer-version"]) }
        p = try peer(); p.cliproxyapiPath = "/x/it's"
        #expect(throws: PeerError.unsafePath) { try PeerSSH.command(p, remote: .cliproxyapi, arguments: ["-claude-login"]) }
    }

    @Test func tunnelArgvHasSocketForwardAndHardeningAndNoSecrets() throws {
        let p = try peer()
        let argv = try PeerSSH.tunnel(p, socketPath: "/tmp/t3/peer.sock")
        #expect(argv.contains("-N"))
        let i = try #require(argv.firstIndex(of: "-L"))
        #expect(argv[i + 1] == "/tmp/t3/peer.sock:127.0.0.1:8317")
        for option in ["StreamLocalBindMask=0177", "StreamLocalBindUnlink=yes", "BatchMode=yes", "StrictHostKeyChecking=yes",
                       "ExitOnForwardFailure=yes", "ConnectTimeout=5", "ServerAliveInterval=15", "ServerAliveCountMax=2"] {
            let at = argv.firstIndex(of: option)
            #expect(at != nil && argv[at! - 1] == "-o", "\(option)")
        }
        #expect(argv.last == "imrlopez@100.104.95.70")
        let text = argv.joined(separator: " ").lowercased()
        #expect(!argv.contains("-i") && !text.contains("identityfile") && !text.contains("token") && !text.contains("secret") && !text.contains("password"))
        #expect(throws: PeerError.unsafePath) { try PeerSSH.tunnel(p, socketPath: "/tmp/a:b/peer.sock") }
        var other = p; other.peerHubPort = 9000
        #expect(try PeerSSH.tunnel(other, socketPath: "/tmp/s").contains("/tmp/s:127.0.0.1:9000"))
    }

    @Test func commandArgvQuotesPathAndForwardsCallbackPort() throws {
        var p = try peer(); p.cliproxyapiPath = "/opt/home brew/bin/cliproxyapi"
        let argv = try PeerSSH.command(p, remote: .cliproxyapi, arguments: ["-claude-login", "-no-browser"], tty: true, forward: 54545)
        #expect(argv.first == "-tt")
        let i = try #require(argv.firstIndex(of: "-L"))
        #expect(argv[i + 1] == "54545:127.0.0.1:54545")
        #expect(argv.last == "'/opt/home brew/bin/cliproxyapi' -claude-login -no-browser")
        #expect(argv[argv.count - 2] == "imrlopez@100.104.95.70")
        #expect(argv.contains("ExitOnForwardFailure=yes"))
        let plain = try PeerSSH.command(try peer(), remote: .none, arguments: ["true"])
        #expect(plain.last == "true" && !plain.contains("-tt") && !plain.contains("-L"))
        #expect(throws: PeerError.unsafeArgument) { try PeerSSH.command(try peer(), remote: .t3Connectors, arguments: ["peer-report;id"]) }
    }

    @Test func enablingFallbackOnSecondPeerDisablesFirst() throws {
        let store = PeerStore(defaults: defaults())
        var a = try peer("A"), b = try peer("B", host: "100.64.0.9")
        a.fallbackEnabled = true
        try store.upsert(a); try store.upsert(b)
        #expect(store.load().first { $0.id == a.id }?.fallbackEnabled == true)
        try store.setFallback(true, for: b.id)
        let loaded = store.load()
        #expect(loaded.first { $0.id == a.id }?.fallbackEnabled == false)
        #expect(loaded.first { $0.id == b.id }?.fallbackEnabled == true)
        #expect(store.fallbackPeer?.id == b.id)
        // Saving an enabled peer through upsert also enforces the rule.
        a.fallbackEnabled = true; try store.upsert(a)
        #expect(store.load().filter(\.fallbackEnabled).map(\.id) == [a.id])
        try store.setFallback(false, for: a.id)
        #expect(store.fallbackPeer == nil)
        b.name = "B2"; try store.upsert(b)
        #expect(store.load().count == 2)
        store.remove(b.id); #expect(store.load().map(\.id) == [a.id])
    }

    @Test func peersRoundTripAndCorruptBlobLoadsEmpty() throws {
        let d = defaults(); let store = PeerStore(defaults: d)
        var p = try peer(); p.peerHubPort = 9000; p.fallbackEnabled = true
        try store.upsert(p)
        #expect(PeerStore(defaults: d).load() == [p])
        let text = String(decoding: try #require(d.data(forKey: PeerStore.key)), as: UTF8.self)
        #expect(text.contains("imrlopez") && !text.lowercased().contains("key\":"))
        d.set(Data("{not json".utf8), forKey: PeerStore.key)
        #expect(store.load().isEmpty)
        d.set("garbage", forKey: PeerStore.key)
        #expect(store.load().isEmpty)
    }

    @Test func decodingDropsPeersWithInvalidFields() throws {
        let d = defaults(); let store = PeerStore(defaults: d)
        let good = try peer()
        var bad = try peer("Bad"); bad.host = "8.8.8.8"
        d.set(try JSONEncoder().encode([good, bad]), forKey: PeerStore.key)
        #expect(store.load().map(\.id) == [good.id])
    }

    // MARK: connection test

    struct FakeRunner: PeerSSHRunning {
        var results: [(Int32, String, String)]
        let calls = CallLog()
        func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult {
            let n = calls.append(arguments)
            let r = results[min(n, results.count - 1)]
            return PeerSSHResult(status: r.0, stdout: Data(r.1.utf8), stderr: Data(r.2.utf8))
        }
        func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void,
                   exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess { throw PeerError.launch }
    }
    final class CallLog: @unchecked Sendable {
        private let lock = NSLock(); private var all: [[String]] = []
        func append(_ a: [String]) -> Int { lock.lock(); defer { lock.unlock() }; all.append(a); return all.count - 1 }
        var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return all }
    }

    func classify(_ results: [(Int32, String, String)]) async throws -> (PeerConnectionResult, [[String]]) {
        let runner = FakeRunner(results: results)
        let result = await PeerConnectionTest.run(try peer(), runner: runner)
        return (result, runner.calls.calls)
    }

    @Test func connectionTestClassifiesRunnerResults() async throws {
        #expect(try await classify([(255, "", "imrlopez@100.104.95.70: Permission denied (publickey).")]).0 == .sshRefused)
        #expect(try await classify([(255, "", "ssh: connect to host 100.104.95.70 port 22: Connection refused")]).0 == .sshRefused)
        #expect(try await classify([(255, "", "Host key verification failed.")]).0 == .hostKeyUnknown)
        #expect(try await classify([(0, "", ""), (127, "", "zsh:1: no such file or directory")]).0 == .peerT3Missing)
        #expect(try await classify([(0, "", ""), (1, "", "unknown command: peer-version")]).0 == .peerT3Missing)
        #expect(try await classify([(0, "", ""), (0, "0.4.0\n", "")]).0 == .reachable(version: "0.4.0"))
        if case .unreachable = try await classify([(255, "", "ssh: connect to host x port 22: Operation timed out")]).0 {} else { Issue.record("expected unreachable") }
    }

    @Test func connectionTestRunsTrueThenPeerVersion() async throws {
        let (_, calls) = try await classify([(0, "", ""), (0, "1\n", "")])
        #expect(calls.count == 2)
        #expect(calls[0].last == "true")
        #expect(calls[1].last == "'/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors' peer-version")
        // A failing first step never reaches the second.
        #expect(try await classify([(255, "", "Permission denied")]).1.count == 1)
    }

    // MARK: real runner

    @Test func systemRunnerRefusesUnvalidatedExecutable() {
        #expect(throws: PeerError.unsafeExecutable) { try SystemPeerSSHRunner.validatedExecutable("/tmp/evil-ssh") }
        #expect(throws: PeerError.unsafeExecutable) { try SystemPeerSSHRunner.validatedExecutable("/usr/bin/does-not-exist") }
        #expect((try? SystemPeerSSHRunner.validatedExecutable()) == "/usr/bin/ssh")
    }

    @Test func systemRunnerRunsToCompletionWithStdinAndStreamsLines() async throws {
        let runner = SystemPeerSSHRunner()
        let result = try await runner.execute("/bin/cat", [], stdin: Data("salt-data\n".utf8), timeout: 5)
        #expect(result.status == 0 && String(decoding: result.stdout, as: UTF8.self) == "salt-data\n")

        let failed = try await runner.execute("/bin/sh", ["-c", "echo oops >&2; exit 7"], stdin: nil, timeout: 5)
        #expect(failed.status == 7 && String(decoding: failed.stderr, as: UTF8.self) == "oops\n")

        let box = LineBox()
        let process = try runner.spawn("/bin/cat", [], line: { stream, text in box.add("\(stream):\(text)") }, exit: { box.exit($0) })
        process.write(Data("one\ntwo".utf8))
        process.write(Data("\nthree\n".utf8))
        for _ in 0..<200 where box.lines.count < 3 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(box.lines == ["stdout:one", "stdout:two", "stdout:three"])
        process.terminate()
        try await box.waitForExit()
    }

    @Test func systemRunnerTimesOutAndKills() async throws {
        let runner = SystemPeerSSHRunner()
        await #expect(throws: PeerError.timedOut) { try await runner.execute("/bin/sh", ["-c", "sleep 30"], stdin: nil, timeout: 0.3) }
    }

    final class LineBox: @unchecked Sendable {
        private let lock = NSLock(); private var _lines: [String] = []; private var status: Int32?
        func add(_ s: String) { lock.lock(); _lines.append(s); lock.unlock() }
        func exit(_ s: Int32) { lock.lock(); status = s; lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
        var exited: Bool { lock.lock(); defer { lock.unlock() }; return status != nil }
        func waitForExit() async throws {
            for _ in 0..<200 {
                if exited { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("process did not exit")
        }
    }
}
