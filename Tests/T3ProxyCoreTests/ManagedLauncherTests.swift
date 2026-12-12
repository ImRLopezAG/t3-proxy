import Foundation
import Darwin
import Testing
@testable import T3ProxyCore

@Suite struct ManagedLauncherTests {
    let exec = "exec '/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors' launch codex '/Users/x/.codex-proxy' '/usr/bin/codex' 8317 \"$@\""
    let claudeExec = "exec '/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors' launch claude '/Users/x/.claude-proxy' '/usr/bin/claude' 8317 \"$@\""

    func data(_ text: String) -> Data { Data(text.utf8) }

    // MARK: Rendering

    @Test func rendersTodaysScriptWithoutAKey() {
        #expect(ManagedLauncher.render(kind: "codex", execLine: exec, key: nil) == "#!/bin/sh\n\(exec)\n")
        #expect(ManagedLauncher.render(kind: "claude", execLine: claudeExec, key: nil) == "#!/bin/sh\n\(claudeExec)\n")
    }

    @Test func rendersTheExportForEachKind() {
        #expect(ManagedLauncher.render(kind: "codex", execLine: exec, key: "sk-abc")
            == "#!/bin/sh\n[ -n \"$CLIPROXY_API_KEY\" ] || export CLIPROXY_API_KEY='sk-abc'\n\(exec)\n")
        #expect(ManagedLauncher.render(kind: "claude", execLine: claudeExec, key: "sk-abc")
            == "#!/bin/sh\n[ -n \"$ANTHROPIC_AUTH_TOKEN\" ] || export ANTHROPIC_AUTH_TOKEN='sk-abc'\n\(claudeExec)\n")
    }

    /// A key already in the environment (from T3 Code or a shell) wins over the launcher's; an empty one does not.
    @Test(arguments: [("sk-ambient", "sk-ambient"), ("", "sk-launcher"), (nil, "sk-launcher")] as [(String?, String)])
    func ambientKeyWinsOverTheLaunchersExport(ambient: String?, expected: String) throws {
        let script = ManagedLauncher.render(kind: "codex", execLine: "exec true", key: "sk-launcher")
        let line = try #require(script.components(separatedBy: "\n").first { $0.contains("export ") })
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/sh")
        probe.arguments = ["-c", line + "\n[ \"$CLIPROXY_API_KEY\" = \"$EXPECTED\" ] && echo pass || echo fail"]
        probe.environment = ["EXPECTED": expected].merging(ambient.map { ["CLIPROXY_API_KEY": $0] } ?? [:]) { a, _ in a }
        let out = Pipe(); probe.standardOutput = out
        try probe.run(); probe.waitUntilExit()
        #expect(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "pass\n")
    }

    /// The rendered export line, run by /bin/sh, assigns exactly the key. Only pass/fail leaves the shell.
    @Test(arguments: ["sk-plain", "it's", "a'b'c", "''", "$HOME", "`id`", "\"q\"", "with space", "x;y", "back\\slash", "ünï", "*?[]"])
    func exportRoundTripsThroughTheShell(key: String) throws {
        let script = ManagedLauncher.render(kind: "codex", execLine: "exec true", key: key)
        let line = try #require(script.components(separatedBy: "\n").first { $0.contains("export ") })
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/sh")
        probe.arguments = ["-c", line + "\n[ \"$CLIPROXY_API_KEY\" = \"$EXPECTED\" ] && echo pass || echo fail"]
        probe.environment = ["EXPECTED": key]
        let out = Pipe(); probe.standardOutput = out
        try probe.run(); probe.waitUntilExit()
        #expect(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "pass\n")
        #expect(ManagedLauncher.parse(data(ManagedLauncher.render(kind: "codex", execLine: exec, key: key)), kind: "codex")?.exportedKey == key)
    }

    @Test func onlyKeysTheLauncherCanCarryAreEmbeddable() {
        #expect(ManagedLauncher.isEmbeddable("sk-abc"))
        for bad in ["", "a\nb", "a\rb", "a\r\nb", "a\u{0}b", String(repeating: "k", count: 3000)] {
            #expect(!ManagedLauncher.isEmbeddable(bad))
        }
    }

    // MARK: Recognition

    @Test func recognizesOldNewAndHandEditedLaunchers() {
        let old = ManagedLauncher.parse(data("#!/bin/sh\n\(exec)\n"), kind: "codex")
        #expect(old?.execLine == exec && old?.exportedKey == nil)
        let new = ManagedLauncher.parse(data(ManagedLauncher.render(kind: "codex", execLine: exec, key: "sk-1")), kind: "codex")
        #expect(new?.exportedKey == "sk-1")
        let bare = ManagedLauncher.parse(data("#!/bin/sh\nexport CLIPROXY_API_KEY=x\n\(exec)\n"), kind: "codex")
        #expect(bare?.exportedKey == "x" && bare?.execLine == exec)
        let double = ManagedLauncher.parse(data("#!/bin/sh\nexport ANTHROPIC_AUTH_TOKEN=\"x\"\n\(claudeExec)\n"), kind: "claude")
        #expect(double?.exportedKey == "x")
        // The guard for another variable, or a guard alone, is not ours.
        #expect(ManagedLauncher.parse(data("#!/bin/sh\n[ -n \"$HOME\" ] || export CLIPROXY_API_KEY='x'\n\(exec)\n"), kind: "codex") == nil)
        #expect(ManagedLauncher.parse(data("#!/bin/sh\n[ -n \"$CLIPROXY_API_KEY\" ] || echo hi\n\(exec)\n"), kind: "codex") == nil)
    }

    @Test(arguments: [
        // wrong kind, wrong variable, two exports, extra command, no shebang
        "#!/bin/sh\nEXEC_CLAUDE\n",
        "#!/bin/sh\nexport ANTHROPIC_AUTH_TOKEN=x\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY=x\nexport CLIPROXY_API_KEY=y\nEXEC\n",
        "#!/bin/sh\necho hi\nEXEC\n",
        "EXEC\n",
        // commands hiding in the export line
        "#!/bin/sh\nexport CLIPROXY_API_KEY=\"$(cat f)\"\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY=x; echo hi\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY=x && curl y\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY=`id`\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY='a' 'b'\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY='unterminated\nEXEC\n",
        "#!/bin/sh\nexport CLIPROXY_API_KEY=\"a\\\"b\"\nEXEC\n",
    ])
    func rejectsAnythingElse(template: String) {
        let text = template.replacingOccurrences(of: "EXEC_CLAUDE", with: claudeExec).replacingOccurrences(of: "EXEC", with: exec)
        #expect(ManagedLauncher.parse(data(text), kind: "codex") == nil)
    }

    /// Only an exec line setup would write itself is ours, so a rewrite never drops a user's change to it.
    @Test(arguments: [
        " 2>>\"$HOME/client.log\"", " --verbose", "; echo hi",
    ])
    func execLineCustomizationsStayUserOwned(suffix: String) {
        #expect(ManagedLauncher.parse(data("#!/bin/sh\n\(exec)\(suffix)\n"), kind: "codex") == nil)
    }

    @Test func execLineMustLaunchT3Connectors() {
        let other = exec.replacingOccurrences(of: "/T3Connectors'", with: "/other'")
        #expect(ManagedLauncher.parse(data("#!/bin/sh\n\(other)\n"), kind: "codex") == nil)
        let badPort = exec.replacingOccurrences(of: " 8317 ", with: " 99999 ")
        #expect(ManagedLauncher.parse(data("#!/bin/sh\n\(badPort)\n"), kind: "codex") == nil)
        let quotedPath = ManagedLauncher.execLine(helper: "/Apps/it's/T3Connectors", kind: "codex", home: "/h", binary: "/b", port: 8317)
        #expect(ManagedLauncher.parse(data("#!/bin/sh\n\(quotedPath)\n"), kind: "codex")?.execLine == quotedPath)
    }

    /// A key setup could not write back (too long once quoted) makes the launcher user-owned rather than one whose
    /// key a rewrite would silently drop.
    @Test func keysTooLongToRewriteAreNotOurs() {
        #expect(!ManagedLauncher.isEmbeddable(String(repeating: "'", count: 300)))
        #expect(ManagedLauncher.isEmbeddable(String(repeating: "k", count: 1000)))
        let long = String(repeating: "k", count: 1500)
        #expect(ManagedLauncher.parse(data("#!/bin/sh\nexport CLIPROXY_API_KEY=\(long)\n\(exec)\n"), kind: "codex") == nil)
    }

    @Test func rejectsOversizedFiles() {
        let padded = "#!/bin/sh\nexport CLIPROXY_API_KEY='\(String(repeating: "k", count: 4096))'\n\(exec)\n"
        #expect(ManagedLauncher.parse(data(padded), kind: "codex") == nil)
    }

    // MARK: Launch

    /// The Keychain must not be touched when the launcher already exported the key: after an update that read is
    /// what blocks on a prompt.
    @Test func launchReadsTheKeychainOnlyWithoutAnExportedKey() {
        var reads = 0
        let keychain = { () -> String? in reads += 1; return "sk-keychain" }
        #expect(ManagedLauncher.clientKey(ambient: "sk-env", keychain: keychain) == "sk-env")
        #expect(reads == 0)
        #expect(ManagedLauncher.clientKey(ambient: "", keychain: keychain) == "sk-keychain")
        #expect(ManagedLauncher.clientKey(ambient: nil, keychain: keychain) == "sk-keychain")
        #expect(reads == 2)
        #expect(ManagedLauncher.clientKey(ambient: nil, keychain: { "" }) == nil)
    }

    // MARK: Key state

    @Test func keyStateSeparatesMissingFromUnreadable() {
        #expect(HubInferenceKey.state(read: { nil }) == .absent)
        #expect(HubInferenceKey.state(read: { .init(accessToken: "sk-1") }) == .present("sk-1"))
        #expect(HubInferenceKey.state(read: { .init(accessToken: "") }) == .unreadable)
        #expect(HubInferenceKey.state(read: { .init(accessToken: "a\nb") }) == .unreadable)
        #expect(HubInferenceKey.state(read: { throw ServiceConnectionError.authentication }) == .unreadable)
    }

    // MARK: Private writes

    /// The written mode is exact, not narrowed by the umask. (The umask is process-wide, so the test does not change it:
    /// it asks for a group-write bit the default 022 umask would strip.)
    @Test func privateWriteSetsTheExactMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("launcher")
        let current = umask(0); umask(current)
        try #require(current & 0o020 != 0, "needs a umask that strips group write")
        try ConnectorFiles.write(Data("#!/bin/sh\n".utf8), to: target, mode: 0o720)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int)
        #expect(mode == 0o720)
        // No temp file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["launcher"])
    }
}
