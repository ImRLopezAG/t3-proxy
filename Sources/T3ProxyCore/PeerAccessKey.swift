import Foundation
import Darwin

public enum PeerAccessKeyError: Error, Equatable { case missing, insecure, storage }

/// The client key peers use to fall back to this Mac's hub. It lives in a 0600 file (Keychain reads over
/// non-interactive SSH are unreliable) and is only ever printed by `peer-key` into the borrowing Mac's Keychain.
public enum PeerAccessKey {
    public static func url(in directory: URL = HealthSnapshot.defaultDirectory) -> URL { directory.appendingPathComponent("peer-access-key") }

    /// 32 random bytes, base64url without padding.
    public static func mint() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func store(_ key: String, directory: URL = HealthSnapshot.defaultDirectory) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try ConnectorFiles.write(Data(key.utf8), to: url(in: directory))
        } catch { throw PeerAccessKeyError.storage }
    }

    /// Refuses a symlink, a file owned by someone else, or one readable beyond its owner.
    public static func read(directory: URL = HealthSnapshot.defaultDirectory) throws -> String {
        let path = url(in: directory).path
        var st = stat()
        guard lstat(path, &st) == 0 else { throw PeerAccessKeyError.missing }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { throw PeerAccessKeyError.insecure }
        guard let data = FileManager.default.contents(atPath: path),
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { throw PeerAccessKeyError.missing }
        return key
    }

    /// For revoking only: still refuses a symlink, but reads a regular file whatever its mode,
    /// so a drifted mode cannot leave the key accepted by the hub after lending is turned off.
    public static func readForRevocation(directory: URL = HealthSnapshot.defaultDirectory) throws -> String {
        let path = url(in: directory).path
        var st = stat()
        guard lstat(path, &st) == 0 else { throw PeerAccessKeyError.missing }
        guard st.st_mode & S_IFMT == S_IFREG else { throw PeerAccessKeyError.insecure }
        guard let data = FileManager.default.contents(atPath: path),
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { throw PeerAccessKeyError.missing }
        return key
    }

    public static func remove(directory: URL = HealthSnapshot.defaultDirectory) throws {
        let u = url(in: directory)
        var st = stat()
        guard lstat(u.path, &st) == 0 else { return }
        do { try FileManager.default.removeItem(at: u) } catch { throw PeerAccessKeyError.storage }
    }
}

/// The `peer-version`, `peer-report` and `peer-key` subcommands of `T3Connectors`, run on this Mac by a peer over SSH.
public enum PeerCommand {
    public static let commands: Set<String> = ["peer-version", "peer-report", "peer-key"]
    /// Used when the binary runs outside the app bundle.
    public static let buildVersion = "0.3.4"
    /// A snapshot entry evaluated longer ago than this is reported as stale.
    public static let healthStaleAfter: TimeInterval = 3600

    public struct Report: Codable, Sendable {
        public struct Login: Codable, Sendable {
            public let provider: String, label: String, fileHash: String, disabled: Bool
            public let expired: Date?, lastRefresh: Date?, fingerprint: String?, isExpired: Bool
            public let health: AccountHealthState?, healthStale: Bool?
        }
        public var v = 1
        public let generatedAt: Date
        public let logins: [Login]
    }

    /// A 64-hex salt, optionally followed by one newline; anything else is nil.
    public static func salt(_ input: Data) -> Data? {
        var s = String(decoding: input, as: UTF8.self)
        if s.hasSuffix("\r\n") { s.removeLast(2) } else if s.hasSuffix("\n") { s.removeLast() }
        guard s.utf8.count == 64, s.allSatisfy(\.isHexDigit) else { return nil }
        var out = Data(), i = s.startIndex
        while i < s.endIndex { let j = s.index(i, offsetBy: 2); out.append(UInt8(s[i..<j], radix: 16)!); i = j }
        return out
    }

    public static func report(salt: Data, authDir: URL, supportDir: URL, now: Date = Date()) -> Report {
        let health = Dictionary((HealthSnapshot.read(directory: supportDir)?.entries ?? []).map { ($0.fileHash, $0) }) { _, last in last }
        return Report(generatedAt: now, logins: AuthDirScanner.scan(directory: authDir, salt: salt).map { l in
            let h = health[l.fileHash]
            return .init(provider: l.provider, label: l.label, fileHash: l.fileHash, disabled: l.disabled, expired: l.expired,
                         lastRefresh: l.lastRefresh, fingerprint: l.fingerprint, isExpired: l.isExpired(at: now),
                         health: h?.state, healthStale: h.map { now.timeIntervalSince($0.evaluatedAt) > healthStaleAfter })
        })
    }

    /// Exit 0 with stdout on success; 2 for bad input, 3 for a missing key, 4 for an unsafe key file. Failures print nothing.
    public static func run(_ command: String, stdin: Data, authDir: URL, supportDir: URL, now: Date = Date(),
                           version: String? = nil) -> (status: Int32, output: Data) {
        switch command {
        case "peer-version":
            let v = version ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? buildVersion
            return (0, json(["v": 1, "version": v] as [String: AnyHashable]))
        case "peer-report":
            guard let salt = salt(stdin) else { return (2, Data()) }
            guard let data = try? HealthSnapshot.coder.encoder.encode(report(salt: salt, authDir: authDir, supportDir: supportDir, now: now)) else { return (1, Data()) }
            return (0, data + Data([10]))
        case "peer-key":
            do { return (0, Data((try PeerAccessKey.read(directory: supportDir) + "\n").utf8)) }
            catch PeerAccessKeyError.insecure { return (4, Data()) }
            catch { return (3, Data()) }
        default: return (2, Data())
        }
    }

    private static func json(_ object: [String: AnyHashable]) -> Data {
        ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()) + Data([10])
    }
}
