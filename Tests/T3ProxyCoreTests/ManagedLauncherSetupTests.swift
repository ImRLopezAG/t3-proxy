import Foundation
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
