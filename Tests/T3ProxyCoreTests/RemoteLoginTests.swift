import Foundation
import Testing
@testable import T3ProxyCore

@Suite struct RemoteLoginTests {
    final class FakeSession: PeerSSHProcess, @unchecked Sendable {
        private let lock = NSLock()
        let arguments: [String]
        let line: @Sendable (PeerSSHStream, String) -> Void
        let exit: @Sendable (Int32) -> Void
        private var _writes: [String] = [], _terminated = false
        init(_ a: [String], _ l: @escaping @Sendable (PeerSSHStream, String) -> Void, _ e: @escaping @Sendable (Int32) -> Void) { arguments = a; line = l; exit = e }
        func write(_ data: Data) { lock.lock(); _writes.append(String(decoding: data, as: UTF8.self)); lock.unlock() }
        func terminate() { lock.lock(); _terminated = true; lock.unlock() }
        var writes: [String] { lock.lock(); defer { lock.unlock() }; return _writes }
        var terminated: Bool { lock.lock(); defer { lock.unlock() }; return _terminated }
        func out(_ lines: String...) { for l in lines { line(.stdout, l) } }
    }

    final class FakeRunner: PeerSSHRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var _sessions: [FakeSession] = []
        let scripts: [@Sendable (FakeSession) -> Void]
        init(_ scripts: [@Sendable (FakeSession) -> Void] = []) { self.scripts = scripts }
        var sessions: [FakeSession] { lock.lock(); defer { lock.unlock() }; return _sessions }
        func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult { throw PeerError.launch }
        func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void,
                   exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess {
            let s = FakeSession(arguments, line, exit)
            lock.lock(); _sessions.append(s); let n = _sessions.count - 1; lock.unlock()
            if n < scripts.count { scripts[n](s) }
            return s
        }
    }

    final class StateLog: @unchecked Sendable {
        private let lock = NSLock(); private var all: [RemoteLoginState] = []
        func add(_ s: RemoteLoginState) { lock.lock(); all.append(s); lock.unlock() }
        var states: [RemoteLoginState] { lock.lock(); defer { lock.unlock() }; return all }
    }

    func peer() throws -> Peer { try Peer(name: "Studio", host: "100.104.95.70", user: "imrlopez") }

    func session(_ runner: FakeRunner, _ provider: RemoteLoginProvider = .claude, timeout: TimeInterval = 60) throws -> (RemoteLoginSession, StateLog) {
        let log = StateLog()
        return (RemoteLoginSession(peer: try peer(), provider: provider, runner: runner, timeout: timeout, onChange: { log.add($0) }), log)
    }

    let claudeURL = "https://claude.ai/oauth/authorize?code=true&client_id=FAKE&state=fake"
    let banner = "Visit the following URL to continue authentication:"

    @Test func happyPathGoesStartingAwaitingSucceeded() throws {
        let runner = FakeRunner([{ s in
            s.out("If you are on a remote server, use ssh -L ...", self.banner, self.claudeURL, "Waiting for Claude authentication callback...",
                  "Authentication saved to /Users/imrlopez/.cli-proxy-api/claude-someone@example.com.json", "Claude authentication successful!")
            s.exit(0)
        }])
        let (login, log) = try session(runner); login.start()
        #expect(log.states == [.starting, .awaitingBrowser(url: URL(string: claudeURL)!, note: nil), .succeeded(label: "claude-•••.json")])
        let args = runner.sessions[0].arguments
        #expect(args.first == "-tt" && args.contains("54545:127.0.0.1:54545"))
        #expect(args.last == "'/opt/homebrew/bin/cliproxyapi' -claude-login -no-browser")
    }

    @Test func nonAllowlistedHostFailsWithoutOpening() throws {
        let runner = FakeRunner([{ s in s.out(self.banner, "https://evil.example/oauth/authorize?x=1") }])
        let (login, log) = try session(runner); login.start()
        #expect(log.states.count == 2 && log.states[0] == .starting)
        guard case .failed = log.states[1] else { Issue.record("expected failure"); return }
        #expect(!log.states.contains { if case .awaitingBrowser = $0 { true } else { false } })
        #expect(runner.sessions[0].terminated)
    }

    @Test func localForwardBindFailureRerunsWithoutForwardAndPastes() throws {
        let runner = FakeRunner([{ s in
            s.line(.stderr, "bind [127.0.0.1]:54545: Address already in use")
            s.line(.stderr, "channel_setup_fwd_listener_tcpip: cannot listen to port: 54545")
            s.line(.stderr, "Could not request local forwarding.")
            s.exit(255)
        }, { s in s.out(self.banner, self.claudeURL) }])
        let (login, log) = try session(runner); login.start()
        #expect(runner.sessions.count == 2)
        #expect(!runner.sessions[1].arguments.contains("-L"))
        let note = "callback port 54545 is busy on this Mac; paste the redirect URL instead"
        #expect(log.states.last == .awaitingBrowser(url: URL(string: claudeURL)!, note: note))
        #expect(login.submitCallback("http://localhost:54545/callback?code=x&state=y"))
    }

    @Test func secondFailureAfterRerunEndsFailed() throws {
        let runner = FakeRunner([{ s in s.line(.stderr, "bind [127.0.0.1]:54545: Address already in use"); s.exit(255) },
                                 { s in s.line(.stderr, "bind [127.0.0.1]:54545: Address already in use"); s.exit(255) }])
        let (login, log) = try session(runner); login.start()
        #expect(runner.sessions.count == 2)
        guard case .failed = log.states.last else { Issue.record("expected failure"); return }
    }

    @Test func submitCallbackWritesOnlyLocalCallbackURLs() throws {
        let runner = FakeRunner([{ s in s.out(self.banner, self.claudeURL) }])
        let (login, _) = try session(runner); login.start()
        #expect(login.submitCallback("http://localhost:54545/callback?code=x&state=y"))
        #expect(runner.sessions[0].writes == ["http://localhost:54545/callback?code=x&state=y\n"])
        #expect(!login.submitCallback("https://claude.ai/callback?code=x"))
        #expect(!login.submitCallback("http://localhost:1455/auth/callback?code=x"))
        #expect(!login.submitCallback("http://localhost:54545/callback?code=x\nrm -rf"))
        #expect(runner.sessions[0].writes.count == 1)
    }

    @Test func cancelDuringAwaitingBrowserTerminatesAndEndsCancelled() throws {
        let runner = FakeRunner([{ s in s.out(self.banner, self.claudeURL) }])
        let (login, log) = try session(runner); login.start()
        login.cancel()
        #expect(runner.sessions[0].terminated)
        #expect(log.states.last == .cancelled)
        runner.sessions[0].exit(143)
        #expect(login.state == .cancelled)
    }

    @Test func codexUsesItsPortAndFlag() throws {
        let url = "https://auth.openai.com/oauth/authorize?client_id=FAKE"
        let runner = FakeRunner([{ s in s.out(self.banner, url) }])
        let (login, log) = try session(runner, .codex); login.start()
        let args = runner.sessions[0].arguments
        #expect(args.contains("1455:127.0.0.1:1455") && args.last?.hasSuffix("-codex-login -no-browser") == true)
        #expect(log.states.last == .awaitingBrowser(url: URL(string: url)!, note: nil))
        #expect(login.submitCallback("http://localhost:1455/auth/callback?code=x&state=y"))
    }

    @Test func exitZeroWithoutSuccessLineIsFailure() throws {
        let runner = FakeRunner([{ s in s.out(self.banner, self.claudeURL, "Waiting for Claude authentication callback..."); s.exit(0) }])
        let (login, log) = try session(runner); login.start()
        guard case .failed = log.states.last else { Issue.record("expected failure"); return }
    }

    @Test func carriageReturnLineEndingsParseTheSame() throws {
        let runner = FakeRunner([{ s in
            s.out(self.banner + "\r", self.claudeURL + "\r", "Authentication saved to /tmp/claude-a@b.co.json\r", "Claude authentication successful!\r")
            s.exit(0)
        }])
        let (login, log) = try session(runner); login.start()
        #expect(log.states == [.starting, .awaitingBrowser(url: URL(string: claudeURL)!, note: nil), .succeeded(label: "claude-•••.json")])
    }

    @Test func peerSidePortInUseFailsWithPeerMessage() throws {
        let runner = FakeRunner([{ s in
            s.out(self.banner, self.claudeURL, "Port 54545 is already in use: listen tcp :54545: bind: address already in use")
            s.exit(1)
        }])
        let (login, log) = try session(runner); login.start()
        #expect(runner.sessions.count == 1)
        #expect(log.states.last == .failed("A login is already running on Studio; try again in a few minutes."))
    }

    @Test func timeoutTerminatesAndFails() async throws {
        let runner = FakeRunner([{ s in s.out(self.banner, self.claudeURL) }])
        let (login, log) = try session(runner, timeout: 0.05); login.start()
        try await Task.sleep(for: .milliseconds(400))
        #expect(runner.sessions[0].terminated)
        guard case .failed = log.states.last else { Issue.record("expected failure"); return }
    }

    @Test func sshConnectFailureNamingAPortIsNotReportedAsBusy() throws {
        let runner = FakeRunner([{ s in
            s.line(.stderr, "ssh: connect to host 100.64.0.2 port 22: Operation timed out")
            s.exit(255)
        }])
        let (login, log) = try session(runner); login.start()
        #expect(log.states.last == .failed("The login on Studio did not finish (ssh exit 255)."))
    }
}
