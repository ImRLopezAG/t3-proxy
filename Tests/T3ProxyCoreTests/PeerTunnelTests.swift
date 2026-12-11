import Foundation
import Testing
@testable import T3ProxyCore

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock(); private var t = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t += s } }
}

private final class FakeProcess: PeerSSHProcess, @unchecked Sendable {
    let exit: @Sendable (Int32) -> Void
    private let lock = NSLock(); private var _terminated = false
    var terminated: Bool { lock.withLock { _terminated } }
    init(exit: @escaping @Sendable (Int32) -> Void) { self.exit = exit }
    func write(_ data: Data) {}
    func terminate() { lock.withLock { _terminated = true } }
}

private final class FakeTunnelRunner: PeerSSHRunning, @unchecked Sendable {
    private let lock = NSLock(); private var _starts: [([String], FakeProcess)] = []
    var starts: [([String], FakeProcess)] { lock.withLock { _starts } }
    func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult { PeerSSHResult(status: 1) }
    func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void, exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess {
        let p = FakeProcess(exit: exit); lock.withLock { _starts.append((arguments, p)) }; return p
    }
}

private final class FakeProbe: @unchecked Sendable {
    private let lock = NSLock(); private var _status: Int? = 200; private var _keys: [String] = []
    var status: Int? { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var keys: [String] { lock.withLock { _keys } }
    func call(_ socket: String, _ key: String) -> Int? { lock.withLock { _keys.append(key); return _status } }
}

@Suite struct PeerTunnelTests {
    let peer = try! Peer(name: "Studio", host: "100.100.1.2", user: "angel", peerHubPort: 8317, fallbackEnabled: true)

    private func make() -> (PeerTunnel, FakeTunnelRunner, FakeProbe, FakeClock) {
        let runner = FakeTunnelRunner(), probe = FakeProbe(), clock = FakeClock()
        let tunnel = PeerTunnel(socketPath: "/tmp/t3-test/peer.sock", runner: runner, probe: { probe.call($0, $1) }, now: { clock.now })
        return (tunnel, runner, probe, clock)
    }

    @Test func spawnGivesUpThenProbeGivesReachableAndStaleProbeDropsBack() async {
        let (tunnel, runner, probe, clock) = make()
        probe.status = nil
        tunnel.configure(peer: peer, key: "pk-FAKE-1")
        await tunnel.tick()
        #expect(runner.starts.count == 1)
        #expect(runner.starts[0].0.contains("-N") && runner.starts[0].0.contains("/tmp/t3-test/peer.sock:127.0.0.1:8317"))
        #expect(tunnel.state == .up)
        #expect(tunnel.peerTarget() == nil)

        probe.status = 200; clock.advance(10)
        await tunnel.tick()
        #expect(tunnel.state == .reachable)
        #expect(tunnel.peerTarget() == FrontDoorPeer(socketPath: "/tmp/t3-test/peer.sock", key: "pk-FAKE-1"))
        #expect(probe.keys.allSatisfy { $0 == "pk-FAKE-1" })

        // Probes keep failing: no success within 20 s drops back to up.
        probe.status = nil
        clock.advance(10); await tunnel.tick()
        #expect(tunnel.state == .reachable)
        clock.advance(10.5); await tunnel.tick()
        #expect(tunnel.state == .up)
        #expect(tunnel.peerTarget() == nil)
    }

    @Test func processExitGoesDownAndRetriesAfterBackoff() async {
        let (tunnel, runner, probe, clock) = make()
        tunnel.configure(peer: peer, key: "pk-FAKE-1")
        await tunnel.tick()
        #expect(tunnel.state == .reachable)
        probe.status = nil
        runner.starts[0].1.exit(255)
        #expect(tunnel.state == .down)
        #expect(tunnel.peerTarget() == nil)
        clock.advance(4); await tunnel.tick()
        #expect(runner.starts.count == 1)
        clock.advance(1); await tunnel.tick()
        #expect(runner.starts.count == 2)
        // The second failure doubles the wait.
        runner.starts[1].1.exit(255)
        clock.advance(9); await tunnel.tick()
        #expect(runner.starts.count == 2)
        clock.advance(1); await tunnel.tick()
        #expect(runner.starts.count == 3)
    }

    @Test func disablingFallbackTearsDownWithoutRestart() async {
        let (tunnel, runner, _, clock) = make()
        tunnel.configure(peer: peer, key: "pk-FAKE-1")
        await tunnel.tick()
        tunnel.configure(peer: nil, key: nil)
        #expect(runner.starts[0].1.terminated)
        #expect(tunnel.state == .down)
        runner.starts[0].1.exit(15)
        clock.advance(600); await tunnel.tick()
        #expect(runner.starts.count == 1)
        #expect(tunnel.state == .down)
    }

    @Test func unauthorizedProbeGatesTheKeyUntilANewKeyArrives() async {
        let (tunnel, _, probe, clock) = make()
        probe.status = 401
        tunnel.configure(peer: peer, key: "pk-FAKE-old")
        await tunnel.tick()
        #expect(tunnel.keyGated)
        #expect(tunnel.peerTarget() == nil)
        for _ in 0..<3 { clock.advance(10); await tunnel.tick() }
        #expect(probe.keys == ["pk-FAKE-old"])

        probe.status = 200
        tunnel.configure(peer: peer, key: "pk-FAKE-new")
        #expect(!tunnel.keyGated)
        await tunnel.tick()
        #expect(probe.keys == ["pk-FAKE-old", "pk-FAKE-new"])
        #expect(tunnel.peerTarget()?.key == "pk-FAKE-new")
    }

    @Test func frontDoorRejectionThroughTheSharedGateStopsProbing() async {
        let (tunnel, _, probe, clock) = make()
        tunnel.configure(peer: peer, key: "pk-FAKE-1")
        await tunnel.tick()
        tunnel.gate.reject("pk-FAKE-1")
        #expect(tunnel.peerTarget() == nil)
        clock.advance(10); await tunnel.tick()
        #expect(probe.keys.count == 1)
        #expect(tunnel.keyGated)
    }

    @Test func realProbeSendsTheKeyOverTheUnixSocket() async throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("t3pt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in _ = path.utf8CString.withUnsafeBytes { memcpy(buf.baseAddress!, $0.baseAddress!, $0.count) } }
        #expect(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0)
        listen(fd, 4)
        let received = Task.detached { () -> String in
            let c = accept(fd, nil, nil); defer { close(c); close(fd) }
            var buf = [UInt8](repeating: 0, count: 4096); let n = read(c, &buf, buf.count)
            let reply = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = reply.withCString { write(c, $0, strlen($0)) }
            return String(decoding: buf.prefix(max(n, 0)), as: UTF8.self)
        }
        #expect(await PeerTunnel.httpProbe(path, "pk-FAKE-probe") == 401)
        let request = await received.value
        #expect(request.hasPrefix("GET /v1/models HTTP/1.1\r\n"))
        #expect(request.contains("Authorization: Bearer pk-FAKE-probe\r\n"))
        #expect(await PeerTunnel.httpProbe(dir.appendingPathComponent("missing.sock").path, "pk-FAKE-probe") == nil)
    }
}
