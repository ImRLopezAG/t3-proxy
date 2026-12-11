import Foundation
import Network

public enum PeerTunnelState: String, Codable, Sendable { case down, connecting, up, reachable }

/// One long-lived socket-forward `ssh` to the single fallback peer. The peer counts as reachable only
/// while `ssh` runs and an authenticated `GET /v1/models` through the socket succeeded in the last 20 s.
/// Driven by `tick()`, which the agent calls about once a second; time comes from `now` so tests can step it.
public final class PeerTunnel: @unchecked Sendable {
    public static let probeInterval: TimeInterval = 10, probeTimeout: TimeInterval = 3, reachableWindow: TimeInterval = 20
    public static let minBackoff: TimeInterval = 5, maxBackoff: TimeInterval = 300
    /// Returns the HTTP status of `GET /v1/models` through the socket with the key, or nil when nothing answered.
    public typealias Probe = @Sendable (_ socketPath: String, _ key: String) async -> Int?

    /// Shared with the front door: a 401/403 from either a probe or a replay stops that key until a different one arrives.
    public let gate: AuthGate
    public let socketPath: String
    private let runner: any PeerSSHRunning
    private let probe: Probe
    private let now: @Sendable () -> Date
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var peer: Peer?, key: String?
    private var process: (any PeerSSHProcess)?
    private var generation = 0
    private var nextStart = Date.distantPast, backoff = PeerTunnel.minBackoff
    private var lastProbe: Date?, lastSuccess: Date?, probing = false, starting = false
    private var published: (PeerTunnelState, Bool)?

    public init(socketPath: String, runner: any PeerSSHRunning = SystemPeerSSHRunner(), gate: AuthGate = AuthGate(),
                probe: @escaping Probe = PeerTunnel.httpProbe, now: @escaping @Sendable () -> Date = Date.init,
                onChange: @escaping @Sendable () -> Void = {}) {
        self.socketPath = socketPath; self.runner = runner; self.gate = gate; self.probe = probe; self.now = now; self.onChange = onChange
    }

    public var state: PeerTunnelState { lock.withLock { stateLocked() } }
    public var keyGated: Bool { lock.withLock { keyGatedLocked() } }
    private func keyGatedLocked() -> Bool { key.map { !gate.permits($0) } ?? false }

    /// Where the front door may replay: only while reachable and the key is not gated.
    public func peerTarget() -> FrontDoorPeer? {
        lock.withLock {
            guard stateLocked() == .reachable, let key, gate.permits(key) else { return nil }
            return FrontDoorPeer(socketPath: socketPath, key: key)
        }
    }

    /// A nil peer (fallback off) tears the tunnel down with no restart. A different peer restarts it.
    public func configure(peer newPeer: Peer?, key newKey: String?) {
        let old: (any PeerSSHProcess)?
        lock.lock()
        let peerChanged = newPeer != peer
        if newKey != key { lastSuccess = nil; lastProbe = nil }
        peer = newPeer; key = newKey
        if peerChanged {
            old = process; process = nil; generation += 1
            lastSuccess = nil; lastProbe = nil; nextStart = .distantPast; backoff = Self.minBackoff
        } else { old = nil }
        lock.unlock()
        old?.terminate()
        publishIfChanged()
    }

    /// A network change retries a down tunnel right away instead of waiting out the backoff.
    public func networkChanged() {
        lock.withLock { nextStart = .distantPast; backoff = Self.minBackoff }
    }

    public func stop() { configure(peer: nil, key: nil) }

    /// Starts `ssh` when due, probes when due, and publishes any state change.
    public func tick() async {
        startIfDue()
        let due: (String, Int)? = lock.withLock {
            guard process != nil, !probing, let key, gate.permits(key),
                  lastProbe.map({ now().timeIntervalSince($0) >= Self.probeInterval }) ?? true else { return nil }
            probing = true; lastProbe = now()
            return (key, generation)
        }
        if let (key, gen) = due {
            var status: Int?
            if await gate.admit(key) {
                status = await probe(socketPath, key)
                if status == 401 || status == 403 { gate.reject(key) }
                gate.release(key)
            }
            lock.withLock {
                probing = false
                guard gen == generation, key == self.key else { return }
                if status == 200 { lastSuccess = now(); backoff = Self.minBackoff }
                else if status == 401 || status == 403 { lastSuccess = nil }
            }
        }
        publishIfChanged()
    }

    private func startIfDue() {
        lock.lock()
        guard let peer, process == nil, now() >= nextStart, let argv = try? PeerSSH.tunnel(peer, socketPath: socketPath) else { lock.unlock(); return }
        generation += 1
        let gen = generation
        starting = true
        lock.unlock()
        publishIfChanged()
        let started = try? runner.start(argv, line: { _, _ in }, exit: { [weak self] _ in self?.exited(gen) })
        lock.lock()
        starting = false
        if gen == generation, let started { process = started }
        else if gen == generation { scheduleRetryLocked() }
        let stale = gen != generation ? started : nil
        lock.unlock()
        stale?.terminate()
        publishIfChanged()
    }

    private func exited(_ gen: Int) {
        lock.withLock {
            guard gen == generation, process != nil else { return }
            process = nil; lastSuccess = nil; lastProbe = nil
            scheduleRetryLocked()
        }
        publishIfChanged()
    }

    private func scheduleRetryLocked() {
        nextStart = now().addingTimeInterval(backoff)
        backoff = min(backoff * 2, Self.maxBackoff)
    }

    private func stateLocked() -> PeerTunnelState {
        guard process != nil else { return starting ? .connecting : .down }
        if let lastSuccess, now().timeIntervalSince(lastSuccess) <= Self.reachableWindow, let key, gate.permits(key) { return .reachable }
        return .up
    }

    private func publishIfChanged() {
        let changed: Bool = lock.withLock {
            let current = (stateLocked(), keyGatedLocked())
            defer { published = current }
            return published.map { $0 != current } ?? true
        }
        if changed { onChange() }
    }

    /// `GET /v1/models` with the key as a Bearer credential over the Unix socket; nil on timeout or no answer.
    public static let httpProbe: Probe = { socketPath, key in
        guard let conn = await Conn.open(.unix(path: socketPath), timeout: .seconds(probeTimeout)) else { return nil }
        defer { conn.cancel() }
        // Cancelling the connection ends a pending receive, so the race below always finishes.
        let timer = Task { try await Task.sleep(for: .seconds(probeTimeout)); conn.cancel() }
        defer { timer.cancel() }
        let request = "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(key)\r\nConnection: close\r\n\r\n"
        guard await conn.send(Data(request.utf8)), let head = await Reader(conn).head(limit: FrontDoor.headLimit) else { return nil }
        return FrontDoor.status(head)
    }
}
