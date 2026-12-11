import Foundation
import Testing
@testable import T3ProxyCore

/// Plays the peer: answers `peer-report` by running the real subcommand over a temp auth dir with the salt it got on stdin.
private final class FakeReportRunner: PeerSSHRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(argv: [String], stdin: Data?)] = []
    var calls: [(argv: [String], stdin: Data?)] { lock.withLock { _calls } }
    var authDir: URL, supportDir: URL
    var fail = false
    var override: Data?
    init(authDir: URL, supportDir: URL) { self.authDir = authDir; self.supportDir = supportDir }
    func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult {
        lock.withLock { _calls.append((arguments, stdin)) }
        if fail { throw PeerError.timedOut }
        if let override { return PeerSSHResult(status: 0, stdout: override) }
        let r = PeerCommand.run("peer-report", stdin: stdin ?? Data(), authDir: authDir, supportDir: supportDir)
        return PeerSSHResult(status: r.status, stdout: r.output)
    }
    func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void, exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess {
        throw PeerError.timedOut
    }
}

@Suite struct PeerReportTests {
    let peer = try! Peer(name: "Studio", host: "studio.tail1234.ts.net", user: "imrlopez")

    func dir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("peer-report-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func login(_ dir: URL, _ name: String, type: String, token: String, expired: String? = nil) {
        var o: [String: Any] = ["type": type, "refresh_token": token]
        if let expired { o["expired"] = expired }
        try! JSONSerialization.data(withJSONObject: o).write(to: dir.appendingPathComponent(name))
    }

    @Test func sharedTokenGivesOneDuplicateAndClearsAfterRefresh() async throws {
        let local = dir(), remote = dir(), support = dir()
        login(local, "claude-me@example.com.json", type: "claude", token: "rt-FAKE-shared")
        login(remote, "claude-me@example.com.json", type: "claude", token: "rt-FAKE-shared")
        let runner = FakeReportRunner(authDir: remote, supportDir: support)
        let r = try await PeerReport.fetch(peer, localAuthDir: local, runner: runner)
        #expect(r.duplicates.count == 1)
        let d = try #require(r.duplicates.first)
        #expect(d.provider == "claude" && !d.localLabel.contains("me@example.com") && !d.peerLabel.contains("me@example.com"))
        #expect(r.logins.first?.duplicate == true)

        let t0 = Date()
        var (alerts, state) = AlertRules.evaluate(AlertState(), AlertSnapshot(reachability: .live, accounts: nil, peer: r.alertPeer), settings: AlertSettings(), now: t0)
        let dup = try #require(alerts.first { $0.kind == .duplicateLogin })
        #expect(dup.body.contains(d.localLabel) && dup.body.contains(d.peerLabel) && dup.body.contains("Studio"))
        #expect(!dup.id.contains("example") && state.lastFired[dup.id] != nil)
        // Polling again does not repeat it.
        (alerts, state) = AlertRules.evaluate(state, AlertSnapshot(reachability: .live, accounts: nil, peer: r.alertPeer), settings: AlertSettings(), now: t0 + 60)
        #expect(alerts.isEmpty)

        login(remote, "claude-me@example.com.json", type: "claude", token: "rt-FAKE-rotated")
        let after = try await PeerReport.fetch(peer, localAuthDir: local, runner: runner)
        #expect(after.duplicates.isEmpty && after.logins.allSatisfy { !$0.duplicate })
        (alerts, state) = AlertRules.evaluate(state, AlertSnapshot(reachability: .live, accounts: nil, peer: after.alertPeer), settings: AlertSettings(), now: t0 + 120)
        #expect(alerts.isEmpty && state.lastFired[dup.id] == nil)
    }

    @Test func sameFingerprintUnderDifferentProvidersIsNotDuplicate() async throws {
        let local = dir(), remote = dir()
        login(local, "claude-a.json", type: "claude", token: "rt-FAKE-x")
        login(remote, "codex-a.json", type: "codex", token: "rt-FAKE-x")
        let r = try await PeerReport.fetch(peer, localAuthDir: local, runner: FakeReportRunner(authDir: remote, supportDir: dir()))
        #expect(r.duplicates.isEmpty)
    }

    @Test func otherVersionAsksToUpdatePeer() async throws {
        let runner = FakeReportRunner(authDir: dir(), supportDir: dir())
        runner.override = Data(#"{"v":2,"generatedAt":"2026-12-10T00:00:00Z","logins":[]}"#.utf8)
        await #expect(throws: PeerReportError.versionMismatch(peer: "Studio")) { try await PeerReport.fetch(peer, localAuthDir: dir(), runner: runner) }
        #expect(PeerReportError.versionMismatch(peer: "Studio").localizedDescription == "Update T3 Proxy on Studio.")
    }

    @Test func peerSnapshotNeedsSignInAlertsWithPeerName() async throws {
        let remote = dir(), support = dir(), now = Date()
        login(remote, "claude-b.json", type: "claude", token: "rt-FAKE-b")
        try HealthSnapshot(generatedAt: now, entries: [.init(provider: "claude", fileHash: AuthDirScanner.fileHash("claude-b.json"), state: .needsSignIn, evaluatedAt: now)])
            .write(directory: support)
        let r = try await PeerReport.fetch(peer, localAuthDir: dir(), runner: FakeReportRunner(authDir: remote, supportDir: support))
        #expect(r.logins.first?.health == .needsSignIn && r.logins.first?.partial == false)
        let (alerts, _) = AlertRules.evaluate(AlertState(), AlertSnapshot(reachability: .live, accounts: nil, peer: r.alertPeer), settings: AlertSettings(), now: now)
        #expect(alerts.count == 1 && alerts[0].kind == .peerLoginUnhealthy && alerts[0].title.contains("Studio"))
    }

    @Test func expiredWithoutFreshSnapshotIsPartialAndAlerts() async throws {
        let remote = dir()
        login(remote, "codex-c.json", type: "codex", token: "rt-FAKE-c", expired: "2026-01-01T00:00:00Z")
        let r = try await PeerReport.fetch(peer, localAuthDir: dir(), runner: FakeReportRunner(authDir: remote, supportDir: dir()))
        #expect(r.logins.first?.health == .expired && r.logins.first?.partial == true)
        let (alerts, _) = AlertRules.evaluate(AlertState(), AlertSnapshot(reachability: .live, accounts: nil, peer: r.alertPeer), settings: AlertSettings(), now: Date())
        #expect(alerts.map(\.kind) == [.peerLoginUnhealthy])
    }

    @Test func sshFailureKeepsLastReportStaleWithoutAlerts() async throws {
        let remote = dir()
        login(remote, "codex-c.json", type: "codex", token: "rt-FAKE-c", expired: "2026-01-01T00:00:00Z")
        let runner = FakeReportRunner(authDir: remote, supportDir: dir())
        var tracker = PeerHealthTracker()
        tracker.record(try await PeerReport.fetch(peer, localAuthDir: dir(), runner: runner), at: Date())
        let (_, state) = AlertRules.evaluate(AlertState(), AlertSnapshot(reachability: .live, accounts: nil, peer: tracker.alertPeer), settings: AlertSettings(), now: Date())
        let kept = tracker.result
        runner.fail = true
        do { _ = try await PeerReport.fetch(peer, localAuthDir: dir(), runner: runner); Issue.record("expected failure") }
        catch { tracker.record(error, peer: peer, at: Date()) }
        #expect(tracker.result == kept && tracker.stale && tracker.message?.hasPrefix("Studio unreachable at ") == true)
        #expect(tracker.alertPeer == nil)
        let (alerts, next) = AlertRules.evaluate(state, AlertSnapshot(reachability: .live, accounts: nil, peer: tracker.alertPeer), settings: AlertSettings(), now: Date() + 7200)
        #expect(alerts.isEmpty && next.lastFired == state.lastFired)
    }

    @Test func saltIsFreshHexOnStdinAndNeverInArgv() async throws {
        let runner = FakeReportRunner(authDir: dir(), supportDir: dir())
        _ = try await PeerReport.fetch(peer, localAuthDir: dir(), runner: runner)
        _ = try await PeerReport.fetch(peer, localAuthDir: dir(), runner: runner)
        let salts = runner.calls.map { String(decoding: $0.stdin ?? Data(), as: UTF8.self).trimmingCharacters(in: .newlines) }
        #expect(salts.count == 2 && salts[0] != salts[1])
        for (s, call) in zip(salts, runner.calls) {
            #expect(s.count == 64 && s.allSatisfy(\.isHexDigit))
            #expect(!call.argv.joined(separator: " ").contains(s))
            #expect(call.argv.last?.hasSuffix(" peer-report") == true)
        }
    }

    @Test func olderSettingsDecodeWithPeerKindsOn() throws {
        let s = try JSONDecoder().decode(AlertSettings.self, from: Data(#"{"disabled":["lowQuota"],"threshold":10}"#.utf8))
        #expect(s.isOn(.duplicateLogin) && s.isOn(.peerLoginUnhealthy))
    }
}
