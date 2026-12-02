import Foundation
import Testing
@testable import T3ProxyCore

@Suite struct ProxyProvidersInstalledTests {
    @Test func reportsWhetherT3CodeHasTheProxyProviders() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("t3prov-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = T3CodePaths(home: home.path)
        // No T3 Code for this user: the steps don't apply.
        #expect(T3CodeLocal.proxyProvidersInstalled(paths: paths) == nil)
        try FileManager.default.createDirectory(atPath: paths.userdata, withIntermediateDirectories: true)
        #expect(T3CodeLocal.proxyProvidersInstalled(paths: paths) == false)
        try #"{"providerInstances":{"codex_proxy":{"driver":"codex","config":{"homePath":"~/.codex-proxy"}}}}"#
            .write(toFile: paths.settings, atomically: true, encoding: .utf8)
        #expect(T3CodeLocal.proxyProvidersInstalled(paths: paths) == false)
        _ = try ConnectorSetup(home: home, helper: "/app/T3Connectors", codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317).install()
        #expect(T3CodeLocal.proxyProvidersInstalled(paths: paths) == true)
    }
}
