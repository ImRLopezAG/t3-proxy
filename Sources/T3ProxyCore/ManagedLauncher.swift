import Foundation
import Darwin

/// What the Keychain says about the hub key. `unreadable` (denied, locked, prompt not answered, or a value a launcher
/// can't carry) must never change a launcher: only a confirmed `absent` removes its export line.
public enum HubKeyState: Sendable, Equatable {
    case present(String)
    case absent
    case unreadable
}

/// The `t3-codex` / `t3-claude` launchers T3 Proxy writes into the proxy homes:
///
///     #!/bin/sh
///     [ -n "$CLIPROXY_API_KEY" ] || export CLIPROXY_API_KEY='<hub key>'     (only when a hub key is saved)
///     exec '<app>/Contents/MacOS/T3Connectors' launch codex '<home>' '<binary>' <port> "$@"
///
/// Carrying the key in the script means T3Connectors finds it in its environment and never reads the Keychain at
/// launch, which after an ad-hoc-signed update would block on an "allow access" prompt nobody can click on a
/// headless Mac. The key is a local-only hub client key; CLIProxyAPI already stores it in plain text in config.yaml.
public enum ManagedLauncher {
    static let maxSize = 4096
    /// The longest export value, measured as rendered (single-quoted, so each `'` costs four bytes). Keeps the
    /// script well under `maxSize` whatever the exec line holds, so a launcher we write is always one we recognize.
    static let maxKeyBytes = 1024
    static let launchers = [(kind: "codex", folder: ".codex-proxy"), (kind: "claude", folder: ".claude-proxy")]

    public static func keyVariable(kind: String) -> String { kind == "codex" ? "CLIPROXY_API_KEY" : "ANTHROPIC_AUTH_TOKEN" }

    /// The key `T3Connectors launch` hands the client: a non-empty key already in its environment (the launcher's
    /// export) wins, and only without one is the Keychain read.
    public static func clientKey(ambient: String?, keychain: () -> String?) -> String? {
        if let ambient, !ambient.isEmpty { return ambient }
        return keychain().flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A key the launcher can carry on one line and still recognize afterwards.
    public static func isEmbeddable(_ key: String) -> Bool {
        !key.isEmpty && quoted(key).utf8.count <= maxKeyBytes
            && !key.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" }
    }

    /// Single-quoted for /bin/sh: every byte is literal except `'`, written as `'\''`.
    static func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func execLine(helper: String, kind: String, home: String, binary: String, port: Int) -> String {
        "exec \(quoted(helper)) launch \(kind) \(quoted(home)) \(quoted(binary)) \(port) \"$@\""
    }

    static func render(kind: String, execLine: String, key: String?) -> String {
        let export = key.flatMap { isEmbeddable($0) ? exportLine(kind: kind, key: $0) + "\n" : nil } ?? ""
        return "#!/bin/sh\n" + export + execLine + "\n"
    }

    /// Sets the key only when the environment has none, so a key T3 Code or a shell already passed still wins.
    static func exportLine(kind: String, key: String) -> String {
        let variable = keyVariable(kind: kind)
        return "\(guardPrefix(variable))export \(variable)=\(quoted(key))"
    }

    static func guardPrefix(_ variable: String) -> String { "[ -n \"$\(variable)\" ] || " }

    struct Parsed: Equatable {
        let execLine: String
        /// The literal value the script exports, nil when it exports nothing (or an empty value).
        let exportedKey: String?
    }

    /// The parts of a launcher T3 Proxy owns, or nil for anything a user wrote. Ours is a shebang, at most one
    /// key line for this kind's variable (`exportLine`, or a plain `export <VAR>=<literal>` added by hand), and exactly
    /// the exec line `execLine` renders. Only what `render` reproduces is ours, so a rewrite never drops a user's
    /// redirection, extra argument or a key value it can't carry.
    static func parse(_ data: Data, kind: String) -> Parsed? {
        guard data.count < maxSize, let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard (2...3).contains(lines.count), lines[0] == "#!/bin/sh", let exec = lines.last, isOwnExecLine(exec, kind: kind) else { return nil }
        guard lines.count == 3 else { return Parsed(execLine: exec, exportedKey: nil) }
        // T3 Proxy's own line, or the unconditional `export` a user added by hand before it existed.
        let variable = keyVariable(kind: kind), prefix = "export \(variable)="
        var line = Substring(lines[1])
        if line.hasPrefix(guardPrefix(variable)) { line = line.dropFirst(guardPrefix(variable).count) }
        guard line.hasPrefix(prefix), let value = literal(line.dropFirst(prefix.count)),
              value.isEmpty || isEmbeddable(value) else { return nil }
        return Parsed(execLine: exec, exportedKey: value.isEmpty ? nil : value)
    }

    /// `exec '<…>/T3Connectors' launch <kind> '<home>' '<binary>' <port> "$@"` and nothing else, byte for byte as
    /// `execLine` writes it.
    static func isOwnExecLine(_ line: String, kind: String) -> Bool {
        let launch = " launch \(kind) "
        guard line.hasPrefix("exec "), let helper = singleQuoted(Substring(line).dropFirst(5)),
              helper.value.hasPrefix("/"), helper.value.hasSuffix("/T3Connectors"), helper.rest.hasPrefix(launch),
              let home = singleQuoted(helper.rest.dropFirst(launch.count)), home.rest.first == " ",
              let binary = singleQuoted(home.rest.dropFirst()), binary.rest.first == " ",
              let space = binary.rest.dropFirst().firstIndex(of: " "),
              let port = Int(binary.rest.dropFirst()[..<space]), (1...65535).contains(port) else { return false }
        return line == execLine(helper: helper.value, kind: kind, home: home.value, binary: binary.value, port: port)
    }

    /// One single-quoted shell word at the start of `text` (with `'\''` for a literal quote), and what follows it.
    static func singleQuoted(_ text: Substring) -> (value: String, rest: Substring)? {
        var value = "", rest = text
        while true {
            guard rest.first == "'" else { return nil }
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: "'") else { return nil }
            value += rest[..<close]
            rest = rest[rest.index(after: close)...]
            guard rest.hasPrefix("\\'") else { return (value, rest) }
            value += "'"
            rest = rest.dropFirst(2)
        }
    }

    /// What /bin/sh assigns for one literal word: single-quoted (with `'\''`), double-quoted without `$`, backtick or
    /// backslash, or bare without shell metacharacters. Anything else (substitutions, trailing commands) is nil.
    static func literal(_ raw: Substring) -> String? {
        var word = raw
        while let last = word.last, last == " " || last == "\t" { word = word.dropLast() }
        guard let first = word.first else { return "" }
        if first == "'" {
            guard let word = singleQuoted(word), word.rest.isEmpty else { return nil }
            return word.value
        }
        if first == "\"" {
            let inner = word.dropFirst()
            guard inner.last == "\"" else { return nil }
            let body = inner.dropLast()
            guard !body.contains(where: { "$`\\\"".contains($0) }) else { return nil }
            return String(body)
        }
        guard !word.contains(where: { $0.isWhitespace || "$`\\;&|<>()'\"*?[]{}~#!".contains($0) }) else { return nil }
        return String(word)
    }

    /// The key a rewritten launcher should export: the saved key, nothing when none is saved, or the launcher's own
    /// export when the Keychain can't be read (or holds a value no launcher can carry).
    static func key(for state: HubKeyState, existing: Parsed?) -> String? {
        switch state {
        case .present(let key) where isEmbeddable(key): key
        case .absent: nil
        case .present, .unreadable: existing?.exportedKey
        }
    }

    /// Brings T3 Proxy's existing launchers in line with the hub key: adds, replaces or removes the export line and
    /// keeps key-bearing launchers and their folders private. Never creates a launcher (setup does that), never
    /// touches one a user wrote, and changes nothing when the Keychain is unreadable. Skips when setup holds its
    /// lock; setup refreshes afterwards. Returns the paths it rewrote. Never logs or returns the key.
    @discardableResult
    public static func sync(home: URL, key state: HubKeyState) -> [String] {
        guard state != .unreadable else { return [] }
        let lock = Darwin.open(home.appendingPathComponent(".t3-proxy-setup.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return [] }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return [] }
        defer { flock(lock, LOCK_UN) }
        var changed: [String] = []
        for (kind, folder) in launchers {
            let dir = home.appendingPathComponent(folder), url = dir.appendingPathComponent("t3-\(kind)")
            // A real folder and a regular file only: never follow a link to somewhere else.
            guard fileType(dir.path) == S_IFDIR, fileType(url.path) == S_IFREG,
                  let before = try? Data(contentsOf: url), let parsed = parse(before, kind: kind) else { continue }
            let key = key(for: state, existing: parsed)
            let after = Data(render(kind: kind, execLine: parsed.execLine, key: key).utf8)
            if key != nil { makePrivate(dir.path) }
            guard after != before || (key != nil && mode(url.path) != 0o700) else { continue }
            // Re-read right before replacing so an edit made meanwhile is not overwritten.
            guard (try? Data(contentsOf: url)) == before, (try? ConnectorFiles.write(after, to: url, mode: 0o700)) != nil else { continue }
            changed.append(url.path)
        }
        return changed
    }

    static func makePrivate(_ path: String) {
        let current = mode(path)
        if current & 0o077 != 0 { chmod(path, current & ~0o077) }
    }

    static func fileType(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    static func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }
}
