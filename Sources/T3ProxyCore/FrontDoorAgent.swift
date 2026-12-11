import Foundation
import Darwin

/// Non-secret settings the app writes for the front-door agent. The peer access key stays in the Keychain.
public struct FrontDoorConfig: Codable, Equatable, Sendable {
    public var hubPort: Int
    /// The single fallback peer, or nil when fallback is off (the agent is then a plain pass-through).
    public var peer: Peer?
    /// Bumped when a new peer key is pulled, so the agent re-reads the Keychain.
    public var keyUpdatedAt: Date?
    public init(hubPort: Int = HubPort.defaultPort, peer: Peer? = nil, keyUpdatedAt: Date? = nil) {
        self.hubPort = hubPort; self.peer = peer; self.keyUpdatedAt = keyUpdatedAt
    }
}

/// What the agent reports back to the app. Never carries key material.
public struct FrontDoorStatus: Codable, Equatable, Sendable {
    public var tunnel: PeerTunnelState
    public var reachable: Bool
    public var keyGated: Bool
    public var lastFallbackAt: Date?
    public var updatedAt: Date
    public init(tunnel: PeerTunnelState = .down, reachable: Bool = false, keyGated: Bool = false, lastFallbackAt: Date? = nil, updatedAt: Date = Date()) {
        self.tunnel = tunnel; self.reachable = reachable; self.keyGated = keyGated; self.lastFallbackAt = lastFallbackAt; self.updatedAt = updatedAt
    }
}

/// Files, LaunchAgent plist and launchctl calls for `T3Connectors front-door`, which runs outside the app
/// so launched clients keep working while the app quits, updates or is rebuilt.
public enum FrontDoorAgent {
    public static let label = "dev.t3proxy.front-door"
    public static var defaultLaunchAgentsDirectory: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents") }

    public static func configURL(in dir: URL = HealthSnapshot.defaultDirectory) -> URL { dir.appendingPathComponent("front-door.json") }
    public static func statusURL(in dir: URL = HealthSnapshot.defaultDirectory) -> URL { dir.appendingPathComponent("front-door-status.json") }
    /// SHA-256 digests of peer keys the peer rejected, so an agent restart never resends one.
    public static func rejectedKeysURL(in dir: URL = HealthSnapshot.defaultDirectory) -> URL { dir.appendingPathComponent("front-door-rejected-keys") }
    public static func plistURL(in launchAgents: URL = defaultLaunchAgentsDirectory) -> URL { launchAgents.appendingPathComponent("\(label).plist") }
    public static func keyAccount(_ peerID: UUID) -> String { "peer-access:\(peerID.uuidString)" }

    /// A 0700 directory for the tunnel's Unix socket, so no other local user can reach the peer hub through it.
    public static func socketPath(in dir: URL = HealthSnapshot.defaultDirectory) throws -> String {
        let socketDir = dir.appendingPathComponent("front-door")
        try FileManager.default.createDirectory(at: socketDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(socketDir.path, 0o700) == 0 else { throw ServiceConnectionError.storage }
        return socketDir.appendingPathComponent("peer.sock").path
    }

    public static func writeConfig(_ config: FrontDoorConfig, in dir: URL = HealthSnapshot.defaultDirectory) throws { try write(config, to: configURL(in: dir)) }
    public static func readConfig(in dir: URL = HealthSnapshot.defaultDirectory) -> FrontDoorConfig? { read(configURL(in: dir)) }
    public static func writeStatus(_ status: FrontDoorStatus, in dir: URL = HealthSnapshot.defaultDirectory) throws { try write(status, to: statusURL(in: dir)) }
    public static func readStatus(in dir: URL = HealthSnapshot.defaultDirectory) -> FrontDoorStatus? { read(statusURL(in: dir)) }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try ConnectorFiles.write(try HealthSnapshot.coder.encoder.encode(value), to: url)
    }
    private static func read<T: Decodable>(_ url: URL) -> T? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try? HealthSnapshot.coder.decoder.decode(T.self, from: data)
    }

    public static func plist(executable: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "Label": label, "ProgramArguments": [executable, "front-door"], "KeepAlive": true, "RunAtLoad": true, "ProcessType": "Background",
        ] as [String: Any], format: .xml, options: 0)
    }

    /// Writes the plist and (re)loads it. True when `bootstrap` succeeded.
    @discardableResult
    public static func install(executable: String, launchAgents: URL = defaultLaunchAgentsDirectory, uid: UInt32 = getuid(),
                               runner: ProxyDeckCommandRunner = ProxyDeckRetirement.run) throws -> Bool {
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        let url = plistURL(in: launchAgents)
        try ConnectorFiles.write(try plist(executable: executable), to: url, mode: 0o644)
        _ = runner(["bootout", "gui/\(uid)/\(label)"])
        return runner(["bootstrap", "gui/\(uid)", url.path]) == 0
    }

    public static func remove(launchAgents: URL = defaultLaunchAgentsDirectory, uid: UInt32 = getuid(), runner: ProxyDeckCommandRunner = ProxyDeckRetirement.run) {
        _ = runner(["bootout", "gui/\(uid)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL(in: launchAgents))
    }
}

/// The launcher's routing: the front door when it is listening, the hub otherwise, plus the one client
/// argument that points the CLI at the chosen port. No other argument is ever added.
public enum LaunchRouting {
    /// The provider id `ConnectorSetup` writes into Codex's `config.toml`.
    public static let codexProviderID = "cliproxy"

    public static func port(frontDoorListening: Bool, hubPort: Int) -> Int { frontDoorListening ? Int(FrontDoor.port) : hubPort }

    /// Claude Code applies `settings.json` env over the process environment, but command-line settings outrank it.
    public static func overrideArguments(kind: String, port: Int, hubPort: Int) -> [String] {
        guard port != hubPort else { return [] }
        switch kind {
        case "claude": return ["--settings", #"{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:\#(port)"}}"#]
        case "codex": return ["-c", #"model_providers.\#(codexProviderID).base_url="http://127.0.0.1:\#(port)/v1""#]
        default: return []
        }
    }

    public static func argv(kind: String, binary: String, userArguments: [String], frontDoorListening: Bool, hubPort: Int) -> [String] {
        [binary] + overrideArguments(kind: kind, port: port(frontDoorListening: frontDoorListening, hubPort: hubPort), hubPort: hubPort) + userArguments
    }

    /// A non-blocking loopback connect bounded by `timeout`.
    public static func isListening(port: UInt16 = FrontDoor.port, timeout: TimeInterval = 0.15) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&p, 1, Int32(timeout * 1000)) == 1 else { return false }
        var err: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0
    }
}

public enum PeerKeyPullError: Error, LocalizedError, Equatable {
    case fallbackOff(peer: String), unsafeKeyFile(peer: String), failed(peer: String), storage
    public var errorDescription: String? {
        switch self {
        case .fallbackOff(let p): "Turn on 'Let peers fall back to this Mac' on \(p)."
        case .unsafeKeyFile(let p): "The peer access key file on \(p) has unsafe permissions. Turn fallback off and on again on \(p)."
        case .failed(let p): "Could not get the peer access key from \(p). Test the connection to \(p)."
        case .storage: "The peer access key could not be saved to the Keychain."
        }
    }
}

/// Fetches the peer access key with `ssh <peer> '<T3Connectors> peer-key'` for the caller to store. The key never reaches an error.
public enum PeerKeyPull {
    public static func run(_ peer: Peer, runner: any PeerSSHRunning, timeout: TimeInterval = 15) async throws -> String {
        let result: PeerSSHResult
        do { result = try await runner.run(PeerSSH.command(peer, remote: .t3Connectors, arguments: ["peer-key"]), stdin: nil, timeout: timeout) }
        catch { throw PeerKeyPullError.failed(peer: peer.name) }
        switch result.status {
        case 0: break
        case 3: throw PeerKeyPullError.fallbackOff(peer: peer.name)
        case 4: throw PeerKeyPullError.unsafeKeyFile(peer: peer.name)
        default: throw PeerKeyPullError.failed(peer: peer.name)
        }
        let key = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 256, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw PeerKeyPullError.failed(peer: peer.name)
        }
        return key
    }
}
