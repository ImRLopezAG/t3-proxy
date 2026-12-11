import Foundation

public enum PeerReportError: Error, Equatable, LocalizedError {
    /// The peer speaks a different report version.
    case versionMismatch(peer: String)
    case invalid(peer: String)
    case unreachable(peer: String)
    public var errorDescription: String? {
        switch self {
        case .versionMismatch(let p): "Update T3 Proxy on \(p)."
        case .invalid(let p): "\(p) sent a report T3 Proxy could not read."
        case .unreachable(let p): "\(p) could not be reached."
        }
    }
}

/// One login on the peer, as shown in Peers. Holds masked labels and hashes only.
public struct PeerLogin: Sendable, Equatable, Identifiable {
    public var id: String { fileHash }
    public var provider: String
    public var label: String
    public var fileHash: String
    public var health: AccountHealthState
    /// No fresh health snapshot on the peer: the state comes from its auth file alone.
    public var partial: Bool
    /// The same refresh token is held by a login on this Mac.
    public var duplicate: Bool
}

/// A login held by both Macs with the same refresh token.
public struct PeerDuplicate: Sendable, Equatable {
    public var provider: String
    public var localLabel: String, peerLabel: String
    public var localFileHash: String, peerFileHash: String
}

public struct PeerHealthResult: Sendable, Equatable {
    public var peerID: UUID
    public var peerName: String
    public var generatedAt: Date
    public var logins: [PeerLogin]
    public var duplicates: [PeerDuplicate]

    /// What the alert rules see for this peer.
    public var alertPeer: AlertPeer {
        AlertPeer(name: peerName,
                  logins: logins.map { AlertHealth(key: AuthDirScanner.fileHash("\(peerID.uuidString)|\($0.fileHash)"), label: $0.label, provider: $0.provider, state: $0.health) },
                  duplicates: duplicates.map { AlertDuplicate(key: AuthDirScanner.fileHash("\(peerID.uuidString)|\($0.localFileHash)|\($0.peerFileHash)"),
                                                              provider: $0.provider, localLabel: $0.localLabel, peerLabel: $0.peerLabel) })
    }
}

public enum PeerReport {
    private struct Version: Decodable { let v: Int }

    public static func decode(_ data: Data, peer: String) throws -> PeerCommand.Report {
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else { throw PeerReportError.invalid(peer: peer) }
        guard version.v == 1 else { throw PeerReportError.versionMismatch(peer: peer) }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        do { return try d.decode(PeerCommand.Report.self, from: data) } catch { throw PeerReportError.invalid(peer: peer) }
    }

    /// Matches fingerprints made with one salt on both Macs; only the same provider counts. Peer health comes
    /// from its snapshot while that is fresh, otherwise from the auth file fields, marked partial.
    public static func compare(_ report: PeerCommand.Report, local: [ScannedLogin], peer: Peer) -> PeerHealthResult {
        var duplicates: [PeerDuplicate] = []
        let logins = report.logins.map { p -> PeerLogin in
            let matches = p.fingerprint.map { fp in local.filter { $0.provider == p.provider && $0.fingerprint == fp } } ?? []
            duplicates += matches.map { PeerDuplicate(provider: p.provider, localLabel: $0.label.emailHidden, peerLabel: p.label.emailHidden,
                                                      localFileHash: $0.fileHash, peerFileHash: p.fileHash) }
            let fresh = p.health.flatMap { p.healthStale == true ? nil : $0 }
            return PeerLogin(provider: p.provider.emailHidden, label: p.label.emailHidden, fileHash: p.fileHash,
                             health: fresh ?? (p.isExpired ? .expired : .healthy), partial: fresh == nil, duplicate: !matches.isEmpty)
        }
        return PeerHealthResult(peerID: peer.id, peerName: peer.name, generatedAt: report.generatedAt, logins: logins, duplicates: duplicates)
    }

    /// 32 random bytes, used for one comparison only.
    public static func makeSalt() -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }

    /// Asks the peer for a report keyed by a fresh salt (sent on stdin as 64 hex, never in argv), scans this
    /// Mac with the same salt, and compares. The salt goes out of scope when this returns.
    public static func fetch(_ peer: Peer, localAuthDir: URL, runner: any PeerSSHRunning, timeout: TimeInterval = 30) async throws -> PeerHealthResult {
        let salt = makeSalt()
        let argv = try PeerSSH.command(peer, remote: .t3Connectors, arguments: ["peer-report"])
        let result: PeerSSHResult
        do { result = try await runner.run(argv, stdin: Data((AuthDirScanner.hex(salt) + "\n").utf8), timeout: timeout) }
        catch { throw PeerReportError.unreachable(peer: peer.name) }
        guard result.status == 0 else { throw PeerReportError.unreachable(peer: peer.name) }
        let report = try decode(result.stdout, peer: peer.name)
        return compare(report, local: AuthDirScanner.scan(directory: localAuthDir, salt: salt), peer: peer)
    }
}

/// The last peer report and whether it is still current. A failed run keeps the last report, marks it stale,
/// and gives the rules nothing, so no peer alert is raised or cleared from old data.
public struct PeerHealthTracker: Sendable, Equatable {
    public private(set) var result: PeerHealthResult?
    public private(set) var refreshedAt: Date?
    public private(set) var stale = false
    /// "<peer> unreachable at <time>", or a version or format problem.
    public private(set) var message: String?
    public init() {}

    public mutating func record(_ r: PeerHealthResult, at now: Date) {
        result = r; refreshedAt = now; stale = false; message = nil
    }

    public mutating func record(_ error: Error, peer: Peer, at now: Date) {
        stale = result != nil
        if let e = error as? PeerReportError, case .unreachable = e {
            message = "\(peer.name) unreachable at \(now.formatted(date: .omitted, time: .shortened))"
        } else { message = (error as? LocalizedError)?.errorDescription ?? "\(peer.name) could not be checked." }
    }

    public var alertPeer: AlertPeer? { stale ? nil : result?.alertPeer }
}
