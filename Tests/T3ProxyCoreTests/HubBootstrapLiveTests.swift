import Foundation
import Testing
@testable import T3ProxyCore

/// Opt-in end-to-end check (T3_HUB_E2E=1): the setup edit applied to Homebrew's real template starts a real
/// CLIProxyAPI on a spare loopback port whose management API and client key work. Uses a temp folder only.
@Suite struct HubBootstrapLiveTests {
    @Test func freshTemplateBecomesAWorkingHub() async throws {
        guard ProcessInfo.processInfo.environment["T3_HUB_E2E"] == "1",
              let template = try? String(contentsOfFile: "/opt/homebrew/etc/cliproxyapi.conf.default", encoding: .utf8) else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3hub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = 18417, secret = try ClientKeyGenerator.generate(), client = try ClientKeyGenerator.generate()
        var text = try HubConfigText.apply(.init(managementSecret: secret, clientKey: client, loopbackOnly: true), to: template)
        text = text.replacingOccurrences(of: "\n  port: 8317\n", with: "\n  port: \(port)\n")
            .replacingOccurrences(of: "auth-dir: \"~/.cli-proxy-api\"", with: "auth-dir: \"\(dir.path)/auth\"")
        let conf = dir.appendingPathComponent("cliproxyapi.conf").path
        try text.write(toFile: conf, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/cliproxyapi")
        p.arguments = ["-config", conf]
        p.standardOutput = FileHandle(forWritingAtPath: "/dev/null"); p.standardError = p.standardOutput
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        func status(_ path: String, bearer: String?) async -> Int {
            var r = URLRequest(url: base.appendingPathComponent(path)); r.timeoutInterval = 2
            if let bearer { r.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
            return ((try? await URLSession.shared.data(for: r))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        }
        var up = false
        for _ in 0..<40 { if await status("/", bearer: nil) == 200 { up = true; break }; try await Task.sleep(for: .milliseconds(250)) }
        #expect(up)
        #expect(await status("v8/management/config", bearer: secret) == 200)
        #expect(await status("v8/management/config", bearer: "wrong-key") == 401)
        #expect(await status("v1/models", bearer: client) == 200)
        #expect(await status("v1/models", bearer: "your-api-key-1") == 401)
        // The hub's own reading of its config agrees.
        let digests = try await ManagementClient(endpoint: ProxyEndpoint(port: port)).clientKeyDigests(key: secret)
        #expect(digests == [T3CodeLocal.digest(client)])
    }
}
