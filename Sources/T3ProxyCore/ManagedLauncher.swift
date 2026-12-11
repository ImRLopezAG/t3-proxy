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
///     export CLIPROXY_API_KEY='<hub key>'        (only when a hub key is saved)
///     exec '<app>/Contents/MacOS/T3Connectors' launch codex '<home>' '<binary>' <port> "$@"
///
/// Carrying the key in the script means T3Connectors finds it in its environment and never reads the Keychain at
/// launch, which after an ad-hoc-signed update would block on an "allow access" prompt nobody can click on a
/// headless Mac. The key is a local-only hub client key; CLIProxyAPI already stores it in plain text in config.yaml.
public enum ManagedLauncher {
    /// Larger files are never treated as ours.
    static let maxSize = 4096
    /// Keeps the rendered script well under `maxSize` whatever the exec line holds.
    static let maxKeyBytes = 1024
    /// (kind, proxy home folder) for each launcher.
    static let launchers = [("codex", ".codex-proxy"), ("claude", ".claude-proxy")]

    public static func keyVariable(kind: String) -> String { kind == "codex" ? "CLIPROXY_API_KEY" : "ANTHROPIC_AUTH_TOKEN" }

    /// The key `T3Connectors launch` hands the client: a non-empty key already in its environment (the launcher's
    /// export) wins, and only without one is the Keychain read.
    public static func clientKey(ambient: String?, keychain: () -> String?) -> String? {
        if let ambient, !ambient.isEmpty { return ambient }
        return keychain().flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A key the launcher can carry on one line and still recognize afterwards.
    public static func isEmbeddable(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= maxKeyBytes
            && !key.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" }
    }

    /// Single-quoted for /bin/sh: every byte is literal except `'`, written as `'\''`.
    static func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func execLine(helper: String, kind: String, home: String, binary: String, port: Int) -> String {
        "exec \(quoted(helper)) launch \(kind) \(quoted(home)) \(quoted(binary)) \(port) \"$@\""
    }

    /// The launcher text. `key` is left out unless it is embeddable.
    static func render(kind: String, execLine: String, key: String?) -> String {
        let export = key.flatMap { isEmbeddable($0) ? "export \(keyVariable(kind: kind))=\(quoted($0))\n" : nil } ?? ""
        return "#!/bin/sh\n" + export + execLine + "\n"
    }

    struct Parsed: Equatable {
        let execLine: String
        /// The literal value the script exports, nil when it exports nothing (or an empty value).
        let exportedKey: String?
    }

    /// The parts of a launcher T3 Proxy owns, or nil for anything a user wrote. Ours is a shebang, at most one
    /// `export <VAR>=<literal>` line for this kind's key variable (written by T3 Proxy or added by hand), and the
    /// `exec '<…>/T3Connectors' launch <kind> …` line.
    static func parse(_ data: Data, kind: String) -> Parsed? {
        guard data.count < maxSize, let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard (2...3).contains(lines.count), lines[0] == "#!/bin/sh", let exec = lines.last,
              exec.hasPrefix("exec '"), exec.contains("/T3Connectors' launch \(kind) ") else { return nil }
        guard lines.count == 3 else { return Parsed(execLine: exec, exportedKey: nil) }
        let prefix = "export \(keyVariable(kind: kind))="
        guard lines[1].hasPrefix(prefix), let value = literal(lines[1].dropFirst(prefix.count)) else { return nil }
        return Parsed(execLine: exec, exportedKey: value.isEmpty ? nil : value)
    }

    /// What /bin/sh assigns for one literal word: single-quoted (with `'\''`), double-quoted without `$`, backtick or
    /// backslash, or bare without shell metacharacters. Anything else (substitutions, trailing commands) is nil.
    static func literal(_ raw: Substring) -> String? {
        var word = raw
        while let last = word.last, last == " " || last == "\t" { word = word.dropLast() }
        guard let first = word.first else { return "" }
        if first == "'" {
            var value = "", rest = word
            while true {
                guard rest.first == "'" else { return nil }
                rest = rest.dropFirst()
                guard let close = rest.firstIndex(of: "'") else { return nil }
                value += rest[..<close]
                rest = rest[rest.index(after: close)...]
                if rest.isEmpty { return value }
                guard rest.hasPrefix("\\'") else { return nil }
                value += "'"
                rest = rest.dropFirst(2)
            }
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

    /// Removes group and other access from a folder that will hold a key.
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
