import Foundation
import CryptoKit

/// One hub login as described by its auth file, without secrets. The refresh token only survives as a salted,
/// truncated HMAC, so two Macs can tell a copied login apart from separate sign-ins without ever sharing the token.
public struct ScannedLogin: Codable, Sendable, Equatable {
    /// The hub's `type` (claude, codex, gemini…).
    public let provider: String
    /// The file name without `.json`, email masked (`claude-0a1b-•••`).
    public let label: String
    /// SHA-256 of the auth file name, 16 hex. Matches the same login across the scanner, the health snapshot and peer reports.
    public let fileHash: String
    public let disabled: Bool
    public let expired: Date?
    public let lastRefresh: Date?
    /// `HMAC-SHA256(salt, refresh_token)` as 16 hex; nil when the file has no refresh token.
    public let fingerprint: String?

    public init(provider: String, label: String, fileHash: String, disabled: Bool, expired: Date?, lastRefresh: Date?, fingerprint: String?) {
        self.provider = provider; self.label = label; self.fileHash = fileHash; self.disabled = disabled
        self.expired = expired; self.lastRefresh = lastRefresh; self.fingerprint = fingerprint
    }

    /// The expiry time has passed and no refresh happened after it.
    public func isExpired(at now: Date) -> Bool {
        guard let expired, expired < now else { return false }
        return lastRefresh.map { $0 <= expired } ?? true
    }
}

/// Reads `<auth-dir>/*.json` read-only. Only `type`, `email`, `disabled`, `expired`, `last_refresh` and `refresh_token`
/// are decoded, and the refresh token is fingerprinted at once and dropped.
public enum AuthDirScanner {
    private struct AuthFile: Decodable {
        let type: String?, disabled: Bool?, expired: String?, last_refresh: String?, refresh_token: String?
    }

    public static func scan(directory: URL, salt: Data) -> [ScannedLogin] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().compactMap { name in
            let url = directory.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: url), data.count <= 1 << 20,
                  let file = try? JSONDecoder().decode(AuthFile.self, from: data) else { return nil }
            return ScannedLogin(provider: file.type.map { Privacy.hideEmails($0) } ?? "unknown",
                                label: Privacy.hideEmails(String(name.dropLast(5))), fileHash: fileHash(name),
                                disabled: file.disabled ?? false, expired: date(file.expired), lastRefresh: date(file.last_refresh),
                                fingerprint: file.refresh_token.flatMap { $0.isEmpty ? nil : fingerprint($0, salt: salt) })
        }
    }

    public static func fileHash(_ fileName: String) -> String { hex(Data(SHA256.hash(data: Data(fileName.utf8))).prefix(8)) }

    public static func fingerprint(_ token: String, salt: Data) -> String {
        hex(Data(HMAC<SHA256>.authenticationCode(for: Data(token.utf8), using: SymmetricKey(data: salt))).prefix(8))
    }

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func date(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// The hub config's top-level `auth-dir` (with `~` expanded), else `~/.cli-proxy-api`.
    public static func authDirectory(configText: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let fallback = home.appendingPathComponent(".cli-proxy-api", isDirectory: true)
        guard let text = configText,
              let line = HubConfigText.lines(text).first(where: { HubConfigText.isTopLevel($0) && HubConfigText.keyName($0) == "auth-dir" }) else { return fallback }
        let v = HubConfigText.scalar(line)
        if v == "~" { return home }
        if v.hasPrefix("~/") { return home.appendingPathComponent(String(v.dropFirst(2)), isDirectory: true) }
        return v.hasPrefix("/") ? URL(fileURLWithPath: v, isDirectory: true) : fallback
    }

    /// The auth dir of the installed hub, read from its config when one exists.
    public static func installedAuthDirectory() -> URL {
        authDirectory(configText: HubInstallation.detect().configPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) })
    }
}
