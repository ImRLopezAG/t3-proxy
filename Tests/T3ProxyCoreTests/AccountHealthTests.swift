import Foundation
import Testing
@testable import T3ProxyCore

@Suite struct AccountHealthTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let name = "claude-dev@example.com.json"

    func credential(_ json: String) throws -> Credential {
        try #require(Credential(JSONDecoder().decode(CredentialEntry.self, from: Data(json.utf8))))
    }
    func errored(_ message: String) throws -> Credential {
        try credential(#"{"name":"\#(name)","type":"claude","status":"error","status_message":"\#(message)"}"#)
    }
    func scanned(disabled: Bool = false, expired: Date? = nil, lastRefresh: Date? = nil) -> ScannedLogin {
        ScannedLogin(provider: "claude", label: "claude-dev-•••", fileHash: AuthDirScanner.fileHash(name), disabled: disabled,
                     expired: expired, lastRefresh: lastRefresh, fingerprint: nil)
    }
    func classify(_ c: Credential, _ s: ScannedLogin? = nil, failures: Int = 0, disabledSince: Date? = nil) -> AccountHealthState {
        AccountHealth.classify(c, scanned: s, refreshFailures: failures, disabledSince: disabledSince, now: now)
    }
    func logLine(_ at: Date, file: String? = nil) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return "[\(f.string(from: at))] [--------] [warn ] [conductor.go:812] credential refresh failed for claude (\(file ?? name)): context deadline exceeded"
    }

    @Test func signInMessagesAreClassifiedAtDecode() throws {
        let invalid = try errored("unauthorized (refresh token invalid)")
        #expect(invalid.signInRequired)
        #expect(classify(invalid) == .needsSignIn)
        #expect(classify(try errored("invalid_grant")) == .needsSignIn)
        #expect(classify(try errored("Token has been REVOKED")) == .needsSignIn)
        #expect(classify(try errored("refresh token is invalid")) == .needsSignIn)
        let timeout = try errored("refresh timed out after 30s")
        #expect(!timeout.signInRequired)
        #expect(classify(timeout) == .healthy)
        // Only an error status counts; the raw message is still not stored.
        let active = try credential(#"{"name":"\#(name)","status":"active","status_message":"invalid_grant"}"#)
        #expect(!active.signInRequired)
        #expect(!(invalid.reason ?? "").contains("refresh token invalid"))
    }

    @Test func refreshFailuresNeedThreeWithinSixHours() throws {
        let ok = try credential(#"{"name":"\#(name)","type":"claude","status":"active"}"#)
        #expect(classify(ok, failures: 3) == .refreshFailing)
        #expect(classify(ok, failures: 2) == .healthy)

        func count(_ offsets: [TimeInterval]) -> Int {
            var st = AlertState()
            let tail = LogsTail(enabled: true, lines: offsets.map { logLine(now.addingTimeInterval(-$0)) }, latest: nil, cursor: nil, reset: false)
            #expect(AccountHealth.ingest(tail, into: &st, now: now))
            return st.refreshFailures[AccountHealth.refreshFailureKey(fileName: name)].map { AccountHealth.recentFailures($0, now: now) } ?? 0
        }
        #expect(count([600, 1200, 1800]) == 3)
        #expect(count([600, 1200]) == 2)
        #expect(count([0, 3.5 * 3600, 7 * 3600]) == 2)
        // Re-reading the same lines (no cursor yet) does not double count.
        var st = AlertState()
        let tail = LogsTail(enabled: true, lines: [logLine(now.addingTimeInterval(-60))], latest: nil, cursor: nil, reset: false)
        _ = AccountHealth.ingest(tail, into: &st, now: now); _ = AccountHealth.ingest(tail, into: &st, now: now)
        #expect(st.refreshFailures.values.first?.count == 1)
        // A path or a masked email in the log still keys to the same login.
        #expect(AccountHealth.refreshFailureKey(fileName: "/Users/x/.cli-proxy-api/\(name)") == AccountHealth.refreshFailureKey(fileName: Privacy.hideEmails(name)))
    }

    @Test func loggingOffSkipsRefreshFailureDetection() {
        var st = AlertState(); st.logCursor = "keep"
        let off = LogsTail(enabled: false, lines: [], latest: nil, cursor: nil, reset: false)
        #expect(!AccountHealth.ingest(off, into: &st, now: now))
        #expect(st.refreshFailures.isEmpty && st.logCursor == "keep")
    }

    @Test func disabledBecomesStuckAfterADay() throws {
        let off = try credential(#"{"name":"\#(name)","type":"claude","disabled":true}"#)
        #expect(classify(off, disabledSince: now.addingTimeInterval(-23 * 3600)) == .healthy)
        #expect(classify(off, disabledSince: now.addingTimeInterval(-24 * 3600)) == .stuckDisabled)
        // The scanner's disabled flag counts too, and evaluate records first-seen times.
        let on = try credential(#"{"name":"\#(name)","type":"claude","status":"active"}"#)
        var st = AlertState()
        var h = AccountHealth.evaluate([on], scanned: [scanned(disabled: true)], state: &st, now: now)
        #expect(h.first?.state == .healthy && st.disabledSince[AuthDirScanner.fileHash(name)] == now)
        h = AccountHealth.evaluate([on], scanned: [scanned(disabled: true)], state: &st, now: now.addingTimeInterval(86400))
        #expect(h.first?.state == .stuckDisabled)
        _ = AccountHealth.evaluate([on], scanned: [scanned()], state: &st, now: now.addingTimeInterval(86500))
        #expect(st.disabledSince.isEmpty)
    }

    @Test func expiredOnlyWithoutALaterRefresh() throws {
        let ok = try credential(#"{"name":"\#(name)","type":"claude","status":"active"}"#)
        let hourAgo = now.addingTimeInterval(-3600)
        #expect(classify(ok, scanned(expired: hourAgo, lastRefresh: hourAgo.addingTimeInterval(-60))) == .expired)
        #expect(classify(ok, scanned(expired: hourAgo, lastRefresh: hourAgo.addingTimeInterval(60))) == .healthy)
    }

    @Test func precedencePutsSignInFirst() throws {
        let c = try errored("invalid_grant")
        let hourAgo = now.addingTimeInterval(-3600)
        #expect(classify(c, scanned(expired: hourAgo), failures: 5, disabledSince: now.addingTimeInterval(-90000)) == .needsSignIn)
        let ok = try credential(#"{"name":"\#(name)","type":"claude","disabled":true}"#)
        #expect(classify(ok, scanned(expired: hourAgo), failures: 5, disabledSince: now.addingTimeInterval(-90000)) == .expired)
        #expect(classify(ok, failures: 5, disabledSince: now.addingTimeInterval(-90000)) == .refreshFailing)
    }

    @Test func evaluateMasksLabels() throws {
        var st = AlertState()
        let h = AccountHealth.evaluate([try errored("invalid_grant")], scanned: [], state: &st, now: now)
        #expect(h.count == 1 && !h[0].label.contains("@") && h[0].key == AuthDirScanner.fileHash(name) && h[0].provider == "Claude")
    }
}
