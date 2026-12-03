import Foundation
import Darwin

// From-scratch setup of the CLIProxyAPI hub installed by Homebrew: detection, a narrow config editor and a
// command runner. Secrets pass through here only to be written into the hub's own config; none is logged or returned.

/// Where Homebrew's CLIProxyAPI lives on this Mac.
public struct HubInstallation: Sendable, Equatable {
    public let brew: String?
    public let prefix: String?
    public let binary: String?
    /// `<prefix>/etc/cliproxyapi.conf`, the service's default `-config`. Set only when the file exists.
    public let configPath: String?
    public var installed: Bool { binary != nil }

    public static func detect(prefixes: [String] = ["/opt/homebrew", "/usr/local"]) -> HubInstallation {
        let fm = FileManager.default
        var brew: String?, prefix: String?
        for p in prefixes where fm.isExecutableFile(atPath: p + "/bin/brew") { brew = p + "/bin/brew"; prefix = p; break }
        for p in prefixes where fm.isExecutableFile(atPath: p + "/bin/cliproxyapi") {
            let conf = p + "/etc/cliproxyapi.conf"
            return .init(brew: brew, prefix: p, binary: p + "/bin/cliproxyapi", configPath: fm.fileExists(atPath: conf) ? conf : nil)
        }
        return .init(brew: brew, prefix: prefix, binary: nil, configPath: nil)
    }
}

public enum HubConfigError: Error, Equatable, LocalizedError {
    case unsupported(String)
    public var errorDescription: String? {
        switch self {
        case .unsupported(let what): "The hub's config uses a layout T3 Proxy can't edit safely (\(what)). Edit it by hand, then run setup again."
        }
    }
}

/// What setup changes in the hub's config. Every other line is kept as it is.
public struct HubConfigEdit: Sendable, Equatable {
    /// New `management.secret-key` (plaintext; the hub hashes it on start).
    public var managementSecret: String?
    /// A client key to add to `access.api-keys`; the template's `your-api-key-N` placeholders are removed.
    public var clientKey: String?
    /// Bind `server.host` to 127.0.0.1 when it's empty or a wildcard (all interfaces).
    public var loopbackOnly: Bool
    public init(managementSecret: String? = nil, clientKey: String? = nil, loopbackOnly: Bool = false) {
        self.managementSecret = managementSecret; self.clientKey = clientKey; self.loopbackOnly = loopbackOnly
    }
    public var isEmpty: Bool { managementSecret == nil && clientKey == nil && !loopbackOnly }
}

/// A line-based editor for the few v8 keys setup owns: `management.secret-key`, `server.host` and `access.api-keys`.
/// Only two-space children of top-level blocks are touched, so comments and everything else survive.
public enum HubConfigText {
    struct Block { let header: Int; let end: Int }

    static func lines(_ text: String) -> [String] {
        var l = text.components(separatedBy: "\n")
        if l.last == "" { l.removeLast() }
        return l
    }

    static func isTopLevel(_ line: String) -> Bool {
        guard let f = line.first else { return false }
        return f != " " && f != "\t" && f != "#"
    }

    static func block(_ name: String, in l: [String]) -> Block? {
        guard let h = l.firstIndex(where: { isTopLevel($0) && keyName($0) == name }) else { return nil }
        var e = h + 1
        while e < l.count, !isTopLevel(l[e]) { e += 1 }
        return Block(header: h, end: e)
    }

    /// `key` for `key: value  # comment` lines (any indentation); nil for comments and list items.
    static func keyName(_ line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.hasPrefix("#"), !t.hasPrefix("-"), let colon = t.firstIndex(of: ":") else { return nil }
        return String(t[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    static func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }

    static func child(_ key: String, of b: Block, in l: [String]) -> Int? {
        (b.header + 1..<b.end).first { indent(l[$0]) == 2 && keyName(l[$0]) == key }
    }

    /// The scalar after `key:` with quotes and a trailing comment removed.
    static func scalar(_ line: String) -> String {
        guard let colon = line.firstIndex(of: ":") else { return "" }
        var v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if v.hasPrefix("#") { return "" }
        if let q = v.first, q == "\"" || q == "'" {
            v.removeFirst()
            if let end = v.firstIndex(of: q) { return String(v[..<end]) }
            return v
        }
        if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]) }
        return v.trimmingCharacters(in: .whitespaces)
    }

    static func quoted(_ v: String) throws -> String { try ConnectorFiles.tomlString(v) } // JSON string = YAML double-quoted

    static func value(_ block: String, _ key: String, in text: String) -> String? {
        let l = lines(text)
        guard let b = self.block(block, in: l), let i = child(key, of: b, in: l) else { return nil }
        return scalar(l[i])
    }

    /// Refuses layouts this editor can't read or change safely: the owned blocks written inline (`{…}`, anchors),
    /// children not indented with two spaces, tabs, or a block that appears twice. Call before reading or writing.
    public static func validate(_ text: String) throws {
        let l = lines(text)
        // The document's own keys must start at column 0; an indented root would hide every block from this editor.
        let content = l.filter { let t = $0.trimmingCharacters(in: .whitespaces); return !t.isEmpty && !t.hasPrefix("#") && t != "---" }
        if let first = content.first, !isTopLevel(first) { throw HubConfigError.unsupported("top-level keys are indented") }
        for name in ["server", "management", "access"] {
            let headers = l.indices.filter { isTopLevel(l[$0]) && keyName(l[$0]) == name }
            guard let h = headers.first else { continue }
            guard headers.count == 1 else { throw HubConfigError.unsupported("\(name) appears twice") }
            guard scalar(l[h]).isEmpty else { throw HubConfigError.unsupported("\(name) written inline") }
            guard let b = block(name, in: l) else { continue }
            let body = (b.header + 1..<b.end).filter { let t = l[$0].trimmingCharacters(in: .whitespaces); return !t.isEmpty && !t.hasPrefix("#") }
            if body.contains(where: { l[$0].prefix(while: { $0 == " " || $0 == "\t" }).contains("\t") }) {
                throw HubConfigError.unsupported("tabs in \(name)")
            }
            if let first = body.first, indent(l[first]) != 2 { throw HubConfigError.unsupported("\(name) not indented with two spaces") }
        }
    }

    /// True when the management API is on (a non-empty `management.secret-key`, plaintext or hashed).
    public static func managementEnabled(_ text: String) -> Bool { !(value("management", "secret-key", in: text) ?? "").isEmpty }

    /// `server.port`, when set to a valid number.
    public static func port(_ text: String) -> Int? { value("server", "port", in: text).flatMap(Int.init) }

    /// True when the hub listens beyond this Mac: `server.host` missing, empty or a wildcard.
    public static func listensOnAllInterfaces(_ text: String) -> Bool {
        ["", "0.0.0.0", "::", "[::]"].contains(value("server", "host", in: text) ?? "")
    }

    static func isPlaceholder(_ key: String) -> Bool {
        key.range(of: #"^your-api-key-\d+$"#, options: .regularExpression) != nil
    }

    /// The literal client keys in `access.api-keys` (block list form). Values are only compared, never shown.
    public static func clientKeys(_ text: String) -> [String] {
        let l = lines(text)
        guard let b = block("access", in: l), let k = child("api-keys", of: b, in: l) else { return [] }
        return listItems(after: k, end: b.end, in: l).map { scalar("x:" + $0.value) }
    }

    static func listItems(after k: Int, end: Int, in l: [String]) -> [(index: Int, value: String)] {
        var out: [(Int, String)] = []
        var i = k + 1
        while i < end {
            let t = l[i].trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { i += 1; continue }
            guard indent(l[i]) > 2, t.hasPrefix("- ") else { break }
            out.append((i, String(t.dropFirst(2))))
            i += 1
        }
        return out
    }

    public static func apply(_ edit: HubConfigEdit, to text: String) throws -> String {
        try validate(text)
        var l = lines(text)
        func setChild(_ blockName: String, _ key: String, _ literal: String) {
            let line = "  \(key): \(literal)"
            if let b = block(blockName, in: l) {
                if let i = child(key, of: b, in: l) { l[i] = line } else { l.insert(line, at: b.header + 1) }
            } else {
                if l.last.map({ !$0.isEmpty }) ?? false { l.append("") }
                l.append("\(blockName):"); l.append(line)
            }
        }
        if let secret = edit.managementSecret { setChild("management", "secret-key", try quoted(secret)) }
        if edit.loopbackOnly, listensOnAllInterfaces(text) { setChild("server", "host", "\"127.0.0.1\"") }
        if let key = edit.clientKey {
            let item = "    - " + (try quoted(key))
            if let b = block("access", in: l), let k = child("api-keys", of: b, in: l) {
                let inline = scalar(l[k])
                guard inline.isEmpty || inline == "[]" else { throw HubConfigError.unsupported("access.api-keys written inline") }
                l[k] = "  api-keys:"
                let items = listItems(after: k, end: b.end, in: l)
                let values = items.map { scalar("x:" + $0.value) }
                for item in items.reversed() where isPlaceholder(scalar("x:" + item.value)) { l.remove(at: item.index) }
                if !values.contains(key) { l.insert(item, at: k + 1) }
            } else if let b = block("access", in: l) {
                l.insert(contentsOf: ["  api-keys:", item], at: b.header + 1)
            } else {
                if l.last.map({ !$0.isEmpty }) ?? false { l.append("") }
                l.append(contentsOf: ["access:", "  api-keys:", item])
            }
        }
        return l.joined(separator: "\n") + "\n"
    }

    /// Writes a private backup next to the config, then replaces it atomically. The new config holds keys, so it is
    /// always private to this user (0600), whatever its mode was.
    public static func write(_ text: String, to path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else { throw HubConfigError.unsupported("the config is not a regular file") }
        let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".t3-backup-" + UUID().uuidString.prefix(8))
        try ConnectorFiles.write(try Data(contentsOf: url), to: backup, mode: 0o600, replacing: false)
        try ConnectorFiles.write(Data(text.utf8), to: url, mode: 0o600)
        return backup.path
    }
}

/// Runs Homebrew. Output lines go to `onLine` for progress; nothing secret is ever passed on a command line.
public enum HubCommand {
    public struct Failure: Error, LocalizedError {
        public let command: String, status: Int32, tail: String
        public var errorDescription: String? { "\(command) failed (exit \(status)). \(tail)" }
    }

    public static func run(_ executable: String, _ args: [String], timeout: TimeInterval = 900,
                           onLine: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        let bin = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        env["PATH"] = "\(bin):/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"; env["HOMEBREW_NO_ENV_HINTS"] = "1"; env["NONINTERACTIVE"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        let tail = TailBuffer()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            for line in String(decoding: d, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let s = String(line); tail.append(s); onLine(s)
            }
        }
        let name = ([URL(fileURLWithPath: executable).lastPathComponent] + args).joined(separator: " ")
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int32, Error>) in
                p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
                do { try p.run() } catch { p.terminationHandler = nil; c.resume(throwing: error); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            }
        } onCancel: { if p.isRunning { p.terminate() } }
        pipe.fileHandleForReading.readabilityHandler = nil
        guard status == 0 else { throw Failure(command: name, status: status, tail: tail.text) }
    }

    final class TailBuffer: @unchecked Sendable {
        private let lock = NSLock(); private var lines: [String] = []
        func append(_ s: String) { lock.lock(); lines.append(s); if lines.count > 3 { lines.removeFirst() }; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: " ") }
    }
}

/// A management key setup wrote into the hub's config but hasn't handed to the app yet (the hub didn't start, setup
/// was cancelled, or the Keychain failed). Kept in the Keychain so running setup again can finish without a new key.
public enum PendingManagementKey {
    static let store = ConnectorCredentialStore(account: "hub-setup-pending-management")
    public static func load() -> String? {
        guard let t = (try? store.load())?.accessToken, !t.isEmpty else { return nil }
        return t
    }
    public static func save(_ key: String) throws { try store.save(.init(accessToken: key)) }
    public static func remove() { try? store.remove() }
}
