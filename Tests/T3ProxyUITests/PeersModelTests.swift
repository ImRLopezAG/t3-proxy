import Foundation
import Testing
import T3ProxyCore
@testable import T3ProxyUI

@Suite @MainActor struct PeersModelTests {
    /// Answers `ssh` by the last argv word (the remote command); records every call.
    final class FakeRunner: PeerSSHRunning, @unchecked Sendable {
        let lock = NSLock()
        var calls: [[String]] = []
        let answer: @Sendable (String) -> PeerSSHResult
        init(_ answer: @escaping @Sendable (String) -> PeerSSHResult) { self.answer = answer }
        func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult {
            lock.withLock { calls.append(arguments) }
            return answer(arguments.last ?? "")
        }
        func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void,
                   exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess {
            lock.withLock { calls.append(arguments) }
            throw PeerError.launch
        }
        var tunnelStarted: Bool { lock.lock(); defer { lock.unlock() }; return calls.contains { $0.contains("-N") } }
    }
    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    nonisolated static let fakeKey = "pk-FAKE-0123456789abcdef"

    func make(_ runner: FakeRunner, launchctl: Box<[[String]]> = Box([]), saved: Box<[String]> = Box([]),
              hub: Box<[ClientKeyChange]> = Box([])) -> (PeersModel, PeerStore, URL) {
        let defaults = UserDefaults(suiteName: "peers-model-\(UUID())")!
        let store = PeerStore(defaults: defaults)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("peers-model-\(UUID())")
        let model = PeersModel(store: store, supportDir: dir, launchAgents: dir.appendingPathComponent("LaunchAgents"), executable: "/bin/true",
                               launchctl: { launchctl.value.append($0); return 0 }, ssh: runner,
                               saveKey: { _, key in saved.value.append(key) }, localAuthDir: { dir.appendingPathComponent("auth") },
                               changeHubKey: { hub.value.append($0) }, openURL: { _ in })
        return (model, store, dir)
    }

    func addStudio(_ model: PeersModel) -> Peer {
        #expect(model.addPeer(name: "Studio", host: "100.100.1.2", user: "angel"))
        return model.peers[0]
    }

    @Test func invalidHostShowsValidationErrorAndSavesNothing() {
        let (model, store, _) = make(FakeRunner { _ in .init(status: 0) })
        #expect(!model.addPeer(name: "Studio", host: "192.168.1.5", user: "angel"))
        #expect(model.formError == PeerError.invalidHost.errorDescription)
        #expect(store.load().isEmpty && model.peers.isEmpty)
        #expect(!model.addPeer(name: "Studio", host: "100.100.1.2", user: "angel", peerHubPort: "80"))
        #expect(model.formError == PeerError.invalidPort.errorDescription)
        #expect(store.load().isEmpty)
    }

    @Test func addingAndRemovingPeers() {
        let (model, store, _) = make(FakeRunner { _ in .init(status: 1) })
        let peer = addStudio(model)
        #expect(model.formError == nil && store.load() == [peer])
        model.stopHealthPolling()
        model.removePeer(peer.id)
        #expect(store.load().isEmpty && model.peers.isEmpty)
    }

    @Test func connectionTestMapsEveryCategory() async {
        let cases: [(PeerConnectionResult, String)] = [
            (.reachable(version: "0.3.5"), "Reachable"), (.sshRefused, "SSH refused"), (.hostKeyUnknown, "Host key unknown"),
            (.peerT3Missing, "T3 Proxy missing"), (.unreachable("The peer is not reachable."), "The peer is not reachable."),
        ]
        for (result, fragment) in cases { #expect(PeersModel.message(for: result).contains(fragment)) }
        let (model, _, _) = make(FakeRunner { cmd in
            cmd == "true" ? .init(status: 255, stderr: Data("Host key verification failed.".utf8)) : .init(status: 0)
        })
        let peer = addStudio(model); model.stopHealthPolling()
        await model.testConnection(peer)
        #expect(model.testResults[peer.id] == PeersModel.message(for: .hostKeyUnknown))
    }

    @Test func borrowWithFallbackOffOnPeerShowsInstructionRevertsAndStartsNoTunnel() async {
        let runner = FakeRunner { cmd in cmd.hasSuffix("peer-key") ? .init(status: 3) : .init(status: 0) }
        let launchctl = Box<[[String]]>([]), saved = Box<[String]>([])
        let (model, store, dir) = make(runner, launchctl: launchctl, saved: saved)
        let peer = addStudio(model); model.stopHealthPolling()
        await model.setBorrow(true, for: peer)
        #expect(model.borrowErrors[peer.id] == PeerKeyPullError.fallbackOff(peer: "Studio").errorDescription)
        #expect(store.fallbackPeer == nil && model.peers[0].fallbackEnabled == false)
        #expect(saved.value.isEmpty && launchctl.value.isEmpty && !runner.tunnelStarted)
        #expect(FrontDoorAgent.readConfig(in: dir)?.peer == nil)
    }

    @Test func borrowOnPullsKeyWritesConfigAndInstallsAgentThenOffKeepsPassThrough() async {
        let runner = FakeRunner { cmd in cmd.hasSuffix("peer-key") ? .init(status: 0, stdout: Data((Self.fakeKey + "\n").utf8)) : .init(status: 0) }
        let launchctl = Box<[[String]]>([]), saved = Box<[String]>([])
        let (model, store, dir) = make(runner, launchctl: launchctl, saved: saved)
        let peer = addStudio(model); model.stopHealthPolling()
        await model.setBorrow(true, for: peer)
        #expect(model.borrowErrors[peer.id] == nil)
        #expect(saved.value == [Self.fakeKey] && store.fallbackPeer?.id == peer.id)
        #expect(FrontDoorAgent.readConfig(in: dir)?.peer?.id == peer.id)
        #expect(launchctl.value.contains { $0.first == "bootstrap" })
        launchctl.value = []
        await model.setBorrow(false, for: peer)
        #expect(store.fallbackPeer == nil && FrontDoorAgent.readConfig(in: dir)?.peer == nil)
        #expect(!launchctl.value.contains { $0.first == "bootout" })
        #expect(FileManager.default.fileExists(atPath: FrontDoorAgent.plistURL(in: dir.appendingPathComponent("LaunchAgents")).path))
    }

    @Test func lendingMintsStoresAndRegistersThenRevokesAndDeletes() async throws {
        let hub = Box<[ClientKeyChange]>([])
        let (model, _, dir) = make(FakeRunner { _ in .init(status: 0) }, hub: hub)
        #expect(!model.lending)
        await model.setLending(true)
        #expect(model.lending && model.lendingError == nil)
        let key = try PeerAccessKey.read(directory: dir)
        guard case .add(let added) = hub.value.first else { Issue.record("no add"); return }
        #expect(added == key)
        let attrs = try FileManager.default.attributesOfItem(atPath: PeerAccessKey.url(in: dir).path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        await model.setLending(false)
        guard case .removeKey(let removed) = hub.value.last else { Issue.record("no remove"); return }
        #expect(removed == key && !model.lending)
        #expect(!FileManager.default.fileExists(atPath: PeerAccessKey.url(in: dir).path))
    }

    @Test func lendingFailureLeavesNoKeyFile() async {
        let defaults = UserDefaults(suiteName: "peers-model-\(UUID())")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("peers-model-\(UUID())")
        let model = PeersModel(store: PeerStore(defaults: defaults), supportDir: dir, launchAgents: dir, executable: "/bin/true",
                               launchctl: { _ in 0 }, ssh: FakeRunner { _ in .init(status: 0) }, saveKey: { _, _ in },
                               localAuthDir: { dir }, changeHubKey: { _ in throw ProxyError.unreachable }, openURL: { _ in })
        await model.setLending(true)
        #expect(!model.lending && model.lendingError != nil)
        #expect(!FileManager.default.fileExists(atPath: PeerAccessKey.url(in: dir).path))
    }

    @Test func keyNeverExposed() async throws {
        let runner = FakeRunner { cmd in cmd.hasSuffix("peer-key") ? .init(status: 0, stdout: Data(Self.fakeKey.utf8)) : .init(status: 0) }
        let (model, _, dir) = make(runner)
        let peer = addStudio(model); model.stopHealthPolling()
        await model.setBorrow(true, for: peer)
        await model.setLending(true)
        let minted = try PeerAccessKey.read(directory: dir)
        var dump = ""
        Swift.dump(model, to: &dump)
        let texts = [String(describing: model), String(reflecting: model), dump,
                     "\(model.peers)", "\(model.borrowErrors)", "\(model.testResults)", "\(String(describing: model.lendingError))",
                     "\(String(describing: model.status))", "\(String(describing: model.error))"]
        for t in texts { #expect(!t.contains(Self.fakeKey) && !t.contains(minted)) }
    }

    @Test func statusRowMapsEveryAgentState() throws {
        var peer = try Peer(name: "Studio", host: "100.100.1.2", user: "angel")
        #expect(FallbackRow(peer: peer, status: FrontDoorStatus(tunnel: .reachable, reachable: true)) == .off)
        peer.fallbackEnabled = true
        #expect(FallbackRow(peer: peer, status: nil) == .connecting)
        #expect(FallbackRow(peer: peer, status: FrontDoorStatus(tunnel: .connecting)) == .connecting)
        #expect(FallbackRow(peer: peer, status: FrontDoorStatus(tunnel: .up)) == .connecting)
        #expect(FallbackRow(peer: peer, status: FrontDoorStatus(tunnel: .reachable, reachable: true)) == .reachable)
        #expect(FallbackRow(peer: peer, status: FrontDoorStatus(tunnel: .down)) == .unreachable)
        #expect(FallbackRow(peer: peer, status: FrontDoorStatus(tunnel: .reachable, reachable: true, keyGated: true)) == .keyRejected)
        #expect(FallbackRow.off.title == "Off" && FallbackRow.connecting.title == "Connecting" && FallbackRow.reachable.title == "Reachable"
                && FallbackRow.unreachable.title == "Unreachable (retrying)" && FallbackRow.keyRejected.title == "Peer key rejected")
    }

    @Test func hubPortChangeRewritesTheAgentConfigWhenAlreadyInstalled() throws {
        let launchctl = Box<[[String]]>([])
        let (model, _, dir) = make(FakeRunner { _ in .init(status: 0) }, launchctl: launchctl)
        model.ensureAgentInstalled(hubPort: 8317)
        #expect(FrontDoorAgent.readConfig(in: dir)?.hubPort == 8317)
        let installs = launchctl.value.count
        model.ensureAgentInstalled(hubPort: 8400)
        #expect(FrontDoorAgent.readConfig(in: dir)?.hubPort == 8400)
        #expect(launchctl.value.count == installs)
    }

    @Test func lendingOffRevokesAKeyFileWithDriftedModeAndKeepsAnUnreadableOne() async throws {
        let hub = Box<[ClientKeyChange]>([])
        let (model, _, dir) = make(FakeRunner { _ in .init(status: 0) }, hub: hub)
        await model.setLending(true)
        let url = PeerAccessKey.url(in: dir)
        let key = try PeerAccessKey.read(directory: dir)
        chmod(url.path, 0o644)
        await model.setLending(false)
        guard case .removeKey(let removed) = hub.value.last else { Issue.record("no remove"); return }
        #expect(removed == key && !model.lending && model.lendingError == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        await model.setLending(true)
        let changes = hub.value.count
        chmod(url.path, 0o000)
        defer { chmod(url.path, 0o600) }
        await model.setLending(false)
        #expect(hub.value.count == changes)
        #expect(model.lending && model.lendingError != nil)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func removingTheReportedPeerClearsItsHealthAlerts() async {
        let report = #"{"v":1,"generatedAt":"2026-12-10T00:00:00Z","logins":[]}"#
        let (model, _, _) = make(FakeRunner { cmd in cmd.hasSuffix("peer-report") ? .init(status: 0, stdout: Data(report.utf8)) : .init(status: 0) })
        let peer = addStudio(model); model.stopHealthPolling()
        await model.refreshHealth()
        #expect(model.health.alertPeer != nil)
        model.removePeer(peer.id)
        #expect(model.health.alertPeer == nil && model.health.result == nil)
    }
}
