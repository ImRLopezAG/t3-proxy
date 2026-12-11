import Foundation

/// How a hub login is doing, as classified by T3 Proxy's health rules.
public enum AccountHealthState: String, Codable, Sendable, CaseIterable {
    case healthy, needsSignIn, refreshFailing, stuckDisabled, expired
}

/// The last health classification of each local login, kept in a 0600 `health-snapshot.json` so `peer-report`
/// can hand it to another Mac. Holds no secrets: provider, file-name hash, state and time only.
public struct HealthSnapshot: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public let provider: String
        /// `AuthDirScanner.fileHash` of the login's auth file name.
        public let fileHash: String
        public let state: AccountHealthState
        public let evaluatedAt: Date
        public init(provider: String, fileHash: String, state: AccountHealthState, evaluatedAt: Date) {
            self.provider = provider; self.fileHash = fileHash; self.state = state; self.evaluatedAt = evaluatedAt
        }
    }
    public var v = 1
    public let generatedAt: Date
    public let entries: [Entry]
    public init(generatedAt: Date, entries: [Entry]) { self.generatedAt = generatedAt; self.entries = entries }

    /// `~/Library/Application Support/T3 Proxy`.
    public static var defaultDirectory: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
            .appendingPathComponent("T3 Proxy", isDirectory: true)
    }
    public static func url(in directory: URL = defaultDirectory) -> URL { directory.appendingPathComponent("health-snapshot.json") }

    /// Nil when missing, malformed or of an unknown version.
    public static func read(directory: URL = defaultDirectory) -> HealthSnapshot? {
        guard let data = try? Data(contentsOf: url(in: directory)), let s = try? coder.decoder.decode(HealthSnapshot.self, from: data), s.v == 1 else { return nil }
        return s
    }

    /// Atomically replaces the snapshot at 0600, creating the directory at 0700 when needed.
    public func write(directory: URL = HealthSnapshot.defaultDirectory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try ConnectorFiles.write(try Self.coder.encoder.encode(self), to: Self.url(in: directory))
    }

    static let coder: (encoder: JSONEncoder, decoder: JSONDecoder) = {
        let e = JSONEncoder(), d = JSONDecoder()
        e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; d.dateDecodingStrategy = .iso8601
        return (e, d)
    }()
}
