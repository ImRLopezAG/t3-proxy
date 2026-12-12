import Foundation
import Darwin
import Testing
@testable import T3ProxyCore

@Suite struct ManagedLauncherSetupTests {
    func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("t3launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func refreshesItsOwnLauncherFromAnotherAppLocation() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try ConnectorSetup(home: root, helper: "/Users/x/dev/dist/T3 Proxy.app/Contents/MacOS/T3Connectors",
                               codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317).install()
        let moved = "/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors"
        _ = try ConnectorSetup(home: root, helper: moved, codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317).install()
        for (folder, name) in [(".codex-proxy", "t3-codex"), (".claude-proxy", "t3-claude")] {
            let text = try String(contentsOf: root.appendingPathComponent("\(folder)/\(name)"), encoding: .utf8)
            #expect(text.contains("'\(moved)'"))
        }
    }

    @Test func keepsAHandWrittenLauncher() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let custom = root.appendingPathComponent(".codex-proxy/t3-codex")
        try FileManager.default.createDirectory(at: custom.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexport CLIPROXY_API_KEY=x\nexec codex \"$@\"\n".write(to: custom, atomically: true, encoding: .utf8)
        #expect(throws: ConnectorSetupError.self) {
            try ConnectorSetup(home: root, helper: "/app/T3Connectors", codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317).install()
        }
    }

    // MARK: The hub key in the launchers

    let helper = "/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors"
    let names = [(".codex-proxy", "t3-codex", "CLIPROXY_API_KEY"), (".claude-proxy", "t3-claude", "ANTHROPIC_AUTH_TOKEN")]

    func install(_ root: URL, _ key: HubKeyState, port: Int = 8317) throws {
        _ = try ConnectorSetup(home: root, helper: helper, codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: port, inferenceKey: key).install()
    }
    func text(_ root: URL, _ folder: String, _ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("\(folder)/\(name)"), encoding: .utf8)
    }
    func mode(_ path: String) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }
    func files(_ root: URL, _ folder: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)
    }

    @Test func installWritesTheKeyIntoPrivateLaunchers() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        for (folder, _, _) in names {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        }
        try install(root, .present("sk-synthetic-1"))
        for (folder, name, variable) in names {
            #expect(try text(root, folder, name).contains("\n[ -n \"$\(variable)\" ] || export \(variable)='sk-synthetic-1'\nexec "))
            #expect(try mode(root.appendingPathComponent("\(folder)/\(name)").path) == 0o700)
            #expect(try mode(root.appendingPathComponent(folder).path) & 0o077 == 0)
        }
    }

    @Test func installWithoutAKeyWritesTodaysLauncher() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .absent)
        for (folder, name, _) in names {
            let lines = try text(root, folder, name).components(separatedBy: "\n").filter { !$0.isEmpty }
            #expect(lines.count == 2 && lines[0] == "#!/bin/sh" && lines[1].hasPrefix("exec '\(helper)' launch "))
        }
        #expect(try ConnectorSetup(home: root, helper: helper, codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317, inferenceKey: .absent)
            .install().changed.isEmpty)
    }

    @Test func installKeepsTheKeyWhenTheKeychainCannotBeRead() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .present("sk-x"))
        let before = try names.map { try text(root, $0.0, $0.1) }
        // A different hub port changes the exec line, so setup does rewrite the launchers.
        try install(root, .unreadable, port: 8320)
        for ((folder, name, variable), old) in zip(names, before) {
            let now = try text(root, folder, name)
            #expect(now != old && now.contains("8320"))
            #expect(now.contains(" || export \(variable)='sk-x'\n"))
        }
    }

    @Test func installAdoptsAHandEditedLauncherWithoutABackup() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .absent)
        // The stopgap applied by hand on a headless Mac: an export line above T3 Proxy's exec line.
        let launcher = root.appendingPathComponent(".codex-proxy/t3-codex")
        let exec = try text(root, ".codex-proxy", "t3-codex").components(separatedBy: "\n")[1]
        try "#!/bin/sh\nexport CLIPROXY_API_KEY=sk-by-hand\n\(exec)\n".write(to: launcher, atomically: true, encoding: .utf8)
        try install(root, .present("sk-saved"))
        #expect(try text(root, ".codex-proxy", "t3-codex").contains("export CLIPROXY_API_KEY='sk-saved'"))
        for (folder, _, _) in names { #expect(try !files(root, folder).contains { $0.contains("t3-backup") }) }
    }

    @Test func syncFollowsTheSavedKey() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .absent)
        #expect(ManagedLauncher.sync(home: root, key: .present("sk-new")).count == 2)
        for (folder, name, variable) in names { #expect(try text(root, folder, name).contains("export \(variable)='sk-new'")) }
        #expect(ManagedLauncher.sync(home: root, key: .present("sk-new")).isEmpty)
        let keyed = try names.map { try text(root, $0.0, $0.1) }
        #expect(ManagedLauncher.sync(home: root, key: .unreadable).isEmpty)
        #expect(try names.map { try text(root, $0.0, $0.1) } == keyed)
        #expect(ManagedLauncher.sync(home: root, key: .absent).count == 2)
        for (folder, name, _) in names { #expect(try !text(root, folder, name).contains("export ")) }
    }

    @Test func syncRepairsLooseModesEvenWhenTheTextMatches() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .present("sk-same"))
        for (folder, name, _) in names {
            chmod(root.appendingPathComponent(folder).path, 0o755)
            chmod(root.appendingPathComponent("\(folder)/\(name)").path, 0o755)
        }
        #expect(ManagedLauncher.sync(home: root, key: .present("sk-same")).count == 2)
        for (folder, name, _) in names {
            #expect(try mode(root.appendingPathComponent("\(folder)/\(name)").path) == 0o700)
            #expect(try mode(root.appendingPathComponent(folder).path) & 0o077 == 0)
        }
    }

    @Test func syncKeepsTheExecLineAndSkipsWhatIsNotOurs() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .absent, port: 8399)
        let custom = "#!/bin/sh\nexport ANTHROPIC_AUTH_TOKEN=\"$(cat ~/key)\"\nexec claude \"$@\"\n"
        try custom.write(to: root.appendingPathComponent(".claude-proxy/t3-claude"), atomically: true, encoding: .utf8)
        #expect(ManagedLauncher.sync(home: root, key: .present("sk-k")) == [root.appendingPathComponent(".codex-proxy/t3-codex").path])
        let codex = try text(root, ".codex-proxy", "t3-codex")
        #expect(codex.contains("export CLIPROXY_API_KEY='sk-k'") && codex.contains("'\(helper)' launch codex ") && codex.contains(" 8399 "))
        #expect(try text(root, ".claude-proxy", "t3-claude") == custom)
        // A missing launcher is never created by sync.
        try FileManager.default.removeItem(at: root.appendingPathComponent(".codex-proxy/t3-codex"))
        #expect(ManagedLauncher.sync(home: root, key: .present("sk-other")).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".codex-proxy/t3-codex").path))
    }

    /// The key never lands on, and no mode change reaches, whatever a symlinked launcher or folder points at.
    @Test func syncNeverFollowsSymlinks() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .absent)
        let fm = FileManager.default
        let target = root.appendingPathComponent("elsewhere.sh")
        try fm.copyItem(at: root.appendingPathComponent(".codex-proxy/t3-codex"), to: target)
        chmod(target.path, 0o755)
        try fm.removeItem(at: root.appendingPathComponent(".codex-proxy/t3-codex"))
        try fm.createSymbolicLink(at: root.appendingPathComponent(".codex-proxy/t3-codex"), withDestinationURL: target)
        let realClaude = root.appendingPathComponent("real-claude")
        try fm.moveItem(at: root.appendingPathComponent(".claude-proxy"), to: realClaude)
        chmod(realClaude.path, 0o755)
        try fm.createSymbolicLink(at: root.appendingPathComponent(".claude-proxy"), withDestinationURL: realClaude)
        let before = try [Data(contentsOf: target), Data(contentsOf: realClaude.appendingPathComponent("t3-claude"))]

        #expect(ManagedLauncher.sync(home: root, key: .present("sk-k")).isEmpty)
        #expect(try [Data(contentsOf: target), Data(contentsOf: realClaude.appendingPathComponent("t3-claude"))] == before)
        #expect(try mode(target.path) == 0o755 && mode(realClaude.path) == 0o755)
    }

    @Test func syncWaitsOutARunningSetup() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try install(root, .absent)
        let held = open(root.appendingPathComponent(".t3-proxy-setup.lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(held) }
        #expect(flock(held, LOCK_EX | LOCK_NB) == 0)
        #expect(ManagedLauncher.sync(home: root, key: .present("sk-k")).isEmpty)
        for (folder, name, _) in names { #expect(try !text(root, folder, name).contains("export ")) }
    }

    @Test func detectsWhetherT3CodeRunsAT3ProxyLauncher() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = T3CodePaths(home: root.path)
        #expect(!T3CodeLocal.managedLauncherInUse(paths: paths))
        // Hand-made instances with their own wrappers don't need T3 Proxy's key.
        try FileManager.default.createDirectory(atPath: paths.userdata, withIntermediateDirectories: true)
        try #"{"providerInstances":{"codex_proxy":{"driver":"codex","config":{"homePath":"~/.codex-proxy","binaryPath":"~/.codex-proxy/codex"}}}}"#
            .write(toFile: paths.settings, atomically: true, encoding: .utf8)
        #expect(!T3CodeLocal.managedLauncherInUse(paths: paths))
        try FileManager.default.removeItem(atPath: paths.settings)
        _ = try ConnectorSetup(home: root, helper: "/app/T3Connectors", codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317).install()
        #expect(T3CodeLocal.managedLauncherInUse(paths: paths))
    }
}
