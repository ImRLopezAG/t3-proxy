import Foundation
import Darwin

public enum PeerError: Error, LocalizedError, Equatable {
    case invalidName, invalidHost, invalidUser, invalidPort, unsafePath, unsafeArgument, unsafeExecutable, launch, timedOut
    public var errorDescription: String? {
        switch self {
        case .invalidName: "Give the peer a name."
        case .invalidHost: "Use the peer's Tailscale address: 100.64.0.0/10, fd7a:115c:a1e0::/48 or a *.ts.net name."
        case .invalidUser: "The SSH user may only contain lowercase letters, digits, dots, dashes and underscores."
        case .invalidPort: "The peer hub port must be between 1024 and 65535."
        case .unsafePath: "Paths on the peer must be absolute and use only letters, digits, spaces and . _ / + -"
        case .unsafeArgument: "That remote command argument is not allowed."
        case .unsafeExecutable: "ssh refused: /usr/bin/ssh must be a trusted file with safe ownership and permissions."
        case .launch: "ssh could not be started."
        case .timedOut: "ssh timed out."
        }
    }
}

public enum PeerValidation {
    private static func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }

    /// IPv4 in 100.64.0.0/10, IPv6 in fd7a:115c:a1e0::/48, or a `*.ts.net` hostname. Nothing else reaches `ssh`.
    public static func isTailscaleHost(_ host: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let bytes = withUnsafeBytes(of: &v4) { Array($0) }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &v4, &text, socklen_t(text.count)) != nil, String(cString: text) == host else { return false }
            return bytes[0] == 100 && (64...127).contains(bytes[1])
        }
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0.prefix(6)) } == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        }
        return matches(host.lowercased(), #"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+ts\.net\z"#)
    }
    public static func isValidUser(_ user: String) -> Bool { matches(user, #"^[a-z_][a-z0-9_.-]{0,31}\z"#) }
    public static func isSafePath(_ path: String) -> Bool { matches(path, #"^/[A-Za-z0-9 ._/+-]+\z"#) }
    /// Fixed argv tokens such as `peer-report` or `-claude-login`.
    static func isSafeArgument(_ token: String) -> Bool { matches(token, #"^[A-Za-z0-9._=-]+\z"#) }
    /// A local socket path used inside `-L`, where `:` separates fields.
    static func isSafeSocketPath(_ path: String) -> Bool { matches(path, #"^/[^:\x00-\x1f\x7f]+\z"#) }
}

/// A Mac that can borrow logins and receive remote sign-ins. Non-secret fields only: the peer access key lives in the Keychain.
public struct Peer: Codable, Equatable, Identifiable, Sendable {
    public static let defaultCLIProxyAPIPath = "/opt/homebrew/bin/cliproxyapi"
    public static let defaultT3ConnectorsPath = "/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors"

    public var id: UUID
    public var name: String
    public var host: String
    public var user: String
    public var cliproxyapiPath: String
    public var t3ConnectorsPath: String
    public var peerHubPort: Int
    public var fallbackEnabled: Bool

    public init(id: UUID = UUID(), name: String, host: String, user: String,
                cliproxyapiPath: String = Peer.defaultCLIProxyAPIPath, t3ConnectorsPath: String = Peer.defaultT3ConnectorsPath,
                peerHubPort: Int = HubPort.defaultPort, fallbackEnabled: Bool = false) throws {
        self.id = id; self.name = name.trimmingCharacters(in: .whitespacesAndNewlines); self.host = host; self.user = user
        self.cliproxyapiPath = cliproxyapiPath; self.t3ConnectorsPath = t3ConnectorsPath
        self.peerHubPort = peerHubPort; self.fallbackEnabled = fallbackEnabled
        try validate()
    }

    /// Re-checked before every command is built, so a decoded or mutated value can never reach `ssh` unvalidated.
    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PeerError.invalidName }
        guard PeerValidation.isTailscaleHost(host) else { throw PeerError.invalidHost }
        guard PeerValidation.isValidUser(user) else { throw PeerError.invalidUser }
        guard PeerValidation.isSafePath(cliproxyapiPath), PeerValidation.isSafePath(t3ConnectorsPath) else { throw PeerError.unsafePath }
        guard HubPort.isValid(peerHubPort) else { throw PeerError.invalidPort }
    }
}

/// Peers as JSON in UserDefaults. At most one peer has fallback enabled, so the front door has one unambiguous target.
public struct PeerStore: @unchecked Sendable {
    public static let key = "peers.v1"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Empty for a missing or corrupt blob; peers with invalid fields are dropped.
    public func load() -> [Peer] {
        guard let data = defaults.data(forKey: Self.key), let decoded = try? JSONDecoder().decode([Peer].self, from: data) else { return [] }
        var seenFallback = false
        return decoded.filter { (try? $0.validate()) != nil }.map { peer in
            var peer = peer
            if peer.fallbackEnabled { if seenFallback { peer.fallbackEnabled = false }; seenFallback = true }
            return peer
        }
    }
    public var fallbackPeer: Peer? { load().first(where: \.fallbackEnabled) }

    /// Inserts or replaces by id. Saving an enabled peer turns fallback off on every other peer.
    public func upsert(_ peer: Peer) throws {
        try peer.validate()
        var peers = load()
        if peer.fallbackEnabled { for i in peers.indices { peers[i].fallbackEnabled = false } }
        if let index = peers.firstIndex(where: { $0.id == peer.id }) { peers[index] = peer } else { peers.append(peer) }
        save(peers)
    }
    public func setFallback(_ enabled: Bool, for id: UUID) throws {
        var peers = load()
        guard peers.contains(where: { $0.id == id }) else { return }
        for i in peers.indices { peers[i].fallbackEnabled = enabled && peers[i].id == id }
        save(peers)
    }
    public func remove(_ id: UUID) { save(load().filter { $0.id != id }) }

    private func save(_ peers: [Peer]) {
        if let data = try? JSONEncoder().encode(peers) { defaults.set(data, forKey: Self.key) }
    }
}
