import Foundation
import Testing
@testable import T3ProxyCore

@Suite struct AuthDirScannerTests {
    static let saltA = Data(repeating: 0xA1, count: 32), saltB = Data(repeating: 0xB2, count: 32)
    static let fakeTokens = ["rt-FAKE-refresh-0001", "at-FAKE-access-0001", "id-FAKE-idtoken-0001"]

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-authscan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func writeLogin(_ dir: URL, _ name: String, refresh: String = "rt-FAKE-refresh-0001", disabled: Bool = false,
                    expired: String = "2020-01-02T00:00:00Z", lastRefresh: String = "2020-01-01T00:00:00Z") throws {
        let json: [String: Any] = ["type": "claude", "email": "a@x.com", "disabled": disabled, "expired": expired, "last_refresh": lastRefresh,
                                   "refresh_token": refresh, "access_token": "at-FAKE-access-0001", "id_token": "id-FAKE-idtoken-0001"]
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent(name))
    }

    @Test func expiredLoginIsReportedWithAMaskedLabel() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try writeLogin(dir, "claude-0a1b-a@x.com.json")
        let logins = AuthDirScanner.scan(directory: dir, salt: Self.saltA)
        #expect(logins.count == 1)
        let login = try #require(logins.first)
        #expect(login.provider == "claude" && !login.disabled)
        #expect(login.isExpired(at: Date()))
        #expect(!login.label.contains("@") && login.label.contains("claude"))
        #expect(login.fileHash == AuthDirScanner.fileHash("claude-0a1b-a@x.com.json") && login.fileHash.count == 16)
    }

    @Test func aLaterRefreshMeansNotExpired() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try writeLogin(dir, "claude-a@x.com.json", lastRefresh: "2020-01-03T00:00:00.123Z")
        #expect(AuthDirScanner.scan(directory: dir, salt: Self.saltA).first?.isExpired(at: Date()) == false)
    }

    @Test func fingerprintsDependOnTokenAndSalt() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try writeLogin(dir, "claude-a@x.com.json"); try writeLogin(dir, "claude-b@x.com.json")
        let a = AuthDirScanner.scan(directory: dir, salt: Self.saltA), b = AuthDirScanner.scan(directory: dir, salt: Self.saltB)
        #expect(a.count == 2 && a[0].fingerprint == a[1].fingerprint && a[0].fingerprint?.count == 16)
        #expect(a[0].fingerprint != b[0].fingerprint)
        #expect(AuthDirScanner.fingerprint("rt-FAKE-other", salt: Self.saltA) != a[0].fingerprint)
    }

    @Test func encodedOutputCarriesNoTokens() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try writeLogin(dir, "claude-a@x.com.json")
        let support = try tempDir(); defer { try? FileManager.default.removeItem(at: support) }
        let scanned = String(decoding: try JSONEncoder().encode(AuthDirScanner.scan(directory: dir, salt: Self.saltA)), as: UTF8.self)
        let report = PeerCommand.run("peer-report", stdin: Data(String(repeating: "ab", count: 32).utf8), authDir: dir, supportDir: support)
        let printed = String(decoding: report.output, as: UTF8.self)
        for text in [scanned, printed] {
            for token in Self.fakeTokens { #expect(!text.contains(token)) }
            #expect(!text.contains("a@x.com"))
        }
    }

    @Test func malformedAndForeignFilesAreSkipped() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try writeLogin(dir, "claude-a@x.com.json")
        try Data("{not json".utf8).write(to: dir.appendingPathComponent("broken.json"))
        try Data("[1,2]".utf8).write(to: dir.appendingPathComponent("array.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        #expect(AuthDirScanner.scan(directory: dir, salt: Self.saltA).count == 1)
    }

    @Test func missingDirectoryGivesAnEmptyReport() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("t3-missing-" + UUID().uuidString)
        #expect(AuthDirScanner.scan(directory: missing, salt: Self.saltA).isEmpty)
        let r = PeerCommand.run("peer-report", stdin: Data(String(repeating: "0", count: 64).utf8), authDir: missing, supportDir: missing)
        #expect(r.status == 0)
        let json = try? JSONSerialization.jsonObject(with: r.output) as? [String: Any]
        #expect(json?["v"] as? Int == 1 && (json?["logins"] as? [Any])?.isEmpty == true)
    }

    @Test func peerReportRejectsBadSalts() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try writeLogin(dir, "claude-a@x.com.json")
        for bad in ["zz" + String(repeating: "0", count: 62), String(repeating: "a", count: 63), String(repeating: "a", count: 66), "", "hello"] {
            let r = PeerCommand.run("peer-report", stdin: Data(bad.utf8), authDir: dir, supportDir: dir)
            #expect(r.status == 2 && r.output.isEmpty, "\(bad)")
        }
        #expect(PeerCommand.run("peer-report", stdin: Data((String(repeating: "aB", count: 32) + "\n").utf8), authDir: dir, supportDir: dir).status == 0)
    }

    @Test func peerReportMergesTheHealthSnapshot() throws {
        let dir = try tempDir(), support = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: support) }
        try writeLogin(dir, "claude-a@x.com.json"); try writeLogin(dir, "claude-b@x.com.json")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fresh = HealthSnapshot(generatedAt: now.addingTimeInterval(-60), entries: [
            .init(provider: "claude", fileHash: AuthDirScanner.fileHash("claude-a@x.com.json"), state: .needsSignIn, evaluatedAt: now.addingTimeInterval(-60))])
        try fresh.write(directory: support)
        let mode = try FileManager.default.attributesOfItem(atPath: HealthSnapshot.url(in: support).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(HealthSnapshot.read(directory: support) == fresh)

        func report() throws -> [[String: Any]] {
            let r = PeerCommand.run("peer-report", stdin: Data(String(repeating: "c", count: 64).utf8), authDir: dir, supportDir: support, now: now)
            return try #require((try JSONSerialization.jsonObject(with: r.output) as? [String: Any])?["logins"] as? [[String: Any]])
        }
        let a = AuthDirScanner.fileHash("claude-a@x.com.json")
        var rows = try report()
        let hit = try #require(rows.first { $0["fileHash"] as? String == a })
        #expect(hit["health"] as? String == "needsSignIn" && hit["healthStale"] as? Bool == false)
        #expect(rows.first { $0["fileHash"] as? String != a }?["health"] == nil)

        try HealthSnapshot(generatedAt: now.addingTimeInterval(-7200), entries: [
            .init(provider: "claude", fileHash: a, state: .refreshFailing, evaluatedAt: now.addingTimeInterval(-7200))]).write(directory: support)
        rows = try report()
        let stale = try #require(rows.first { $0["fileHash"] as? String == a })
        #expect(stale["health"] as? String == "refreshFailing" && stale["healthStale"] as? Bool == true)
    }

    @Test func authDirComesFromTheHubConfig() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(AuthDirScanner.authDirectory(configText: "port: 8317\nauth-dir: \"~/hub-auth\" # c\n", home: home).path == "/Users/someone/hub-auth")
        #expect(AuthDirScanner.authDirectory(configText: "auth-dir: /var/auth\n", home: home).path == "/var/auth")
        #expect(AuthDirScanner.authDirectory(configText: "server:\n  auth-dir: /nope\n", home: home).path == "/Users/someone/.cli-proxy-api")
        #expect(AuthDirScanner.authDirectory(configText: nil, home: home).path == "/Users/someone/.cli-proxy-api")
    }

    @Test func peerVersionPrintsJSON() throws {
        let r = PeerCommand.run("peer-version", stdin: Data(), authDir: URL(fileURLWithPath: "/nonexistent"), supportDir: URL(fileURLWithPath: "/nonexistent"))
        let json = try #require(try JSONSerialization.jsonObject(with: r.output) as? [String: Any])
        #expect(r.status == 0 && json["v"] as? Int == 1 && !((json["version"] as? String) ?? "").isEmpty)
    }
}
