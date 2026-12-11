import Foundation

/// One login's health as the alert rules see it. `key` is the hashed auth file name; `label` is masked.
public struct AlertHealth: Sendable, Equatable {
    public var key: String
    public var label: String
    /// The provider's display name.
    public var provider: String
    public var state: AccountHealthState
    public init(key: String, label: String, provider: String, state: AccountHealthState) {
        self.key = key; self.label = label; self.provider = provider; self.state = state
    }
}

/// Pure health rules for local logins: needs sign-in, then expired, then refresh failing, then stuck disabled.
public enum AccountHealth {
    /// Refresh failures within the window that make a login "refresh failing".
    public static let refreshFailureThreshold = 3
    public static let refreshFailureWindow: TimeInterval = 6 * 3600
    /// How long a login may stay disabled before it is reported.
    public static let stuckDisabledAfter: TimeInterval = 24 * 3600
    /// How often an unhealthy login is announced again while the state lasts.
    public static let repeatInterval: TimeInterval = 24 * 3600

    public static func classify(_ c: Credential, scanned: ScannedLogin?, refreshFailures: Int, disabledSince: Date?, now: Date) -> AccountHealthState {
        if c.signInRequired { return .needsSignIn }
        if let s = scanned, let expired = s.expired, expired < now {
            let refreshed = [s.lastRefresh, c.lastRefresh].compactMap { $0 }.max()
            if refreshed.map({ $0 <= expired }) ?? true { return .expired }
        }
        if refreshFailures >= refreshFailureThreshold { return .refreshFailing }
        if let since = disabledSince, now.timeIntervalSince(since) >= stuckDisabledAfter { return .stuckDisabled }
        return .healthy
    }

    public static func recentFailures(_ dates: [Date], now: Date) -> Int {
        dates.filter { now.timeIntervalSince($0) < refreshFailureWindow && $0 <= now.addingTimeInterval(60) }.count
    }

    /// The key a refresh failure is counted under. Log text has emails masked and may carry a path, so both
    /// sides are reduced to the masked file name before hashing.
    public static func refreshFailureKey(fileName: String) -> String {
        var base = (fileName as NSString).lastPathComponent
        if !base.hasSuffix(".json") { base += ".json" }
        return AuthDirScanner.fileHash(Privacy.hideEmails(base))
    }

    private static let failure = try! NSRegularExpression(pattern: #"credential refresh failed for [^\s()]+ \(([^)]+)\)"#, options: [.caseInsensitive])

    /// Refresh failures named in log lines (matched on message text only), with the line's time, else `now`.
    public static func refreshFailures(in lines: [String], now: Date) -> [(key: String, at: Date)] {
        lines.compactMap { raw in
            let ns = raw as NSString
            guard let m = failure.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return (refreshFailureKey(fileName: ns.substring(with: m.range(at: 1))), LogLine(raw).time.flatMap(logDate) ?? now)
        }
    }

    static func logDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: String(s.replacingOccurrences(of: "T", with: " ").prefix(19)))
    }

    /// Adds a log tail's refresh failures to the state and advances its cursor. Returns false when the hub
    /// logs to file is off: nothing is counted and the cursor is kept.
    @discardableResult
    public static func ingest(_ tail: LogsTail, into state: inout AlertState, now: Date) -> Bool {
        guard tail.enabled else { return false }
        for f in refreshFailures(in: tail.lines, now: now) where !(state.refreshFailures[f.key] ?? []).contains(f.at) {
            state.refreshFailures[f.key, default: []].append(f.at)
        }
        state.logCursor = tail.cursor
        state.refreshFailures = state.refreshFailures.compactMapValues { d in
            let kept = d.filter { now.timeIntervalSince($0) < refreshFailureWindow }
            return kept.isEmpty ? nil : kept
        }
        return true
    }

    /// Classifies every credential, recording when each login was first seen disabled.
    public static func evaluate(_ credentials: [Credential], scanned: [ScannedLogin], state: inout AlertState, now: Date) -> [AlertHealth] {
        let byHash = Dictionary(scanned.map { ($0.fileHash, $0) }, uniquingKeysWith: { a, _ in a })
        var disabled: [String: Date] = [:]
        let out = credentials.map { c -> AlertHealth in
            let key = AuthDirScanner.fileHash(c.name)
            let s = byHash[key]
            if c.disabled || s?.disabled == true { disabled[key] = state.disabledSince[key] ?? now }
            let failures = state.refreshFailures[refreshFailureKey(fileName: c.name)].map { recentFailures($0, now: now) } ?? 0
            let st = classify(c, scanned: s, refreshFailures: failures, disabledSince: disabled[key], now: now)
            return AlertHealth(key: key, label: c.label.emailHidden, provider: c.provider == .other ? c.providerName : c.provider.title, state: st)
        }
        state.disabledSince = disabled
        return out
    }
}
