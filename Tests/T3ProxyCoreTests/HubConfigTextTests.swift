import Foundation
import Testing
@testable import T3ProxyCore

/// Fixture shaped like Homebrew's fresh `cliproxyapi.conf` (config.example.yaml, v8 layout). Keys are invented.
@Suite struct HubConfigTextTests {
    let template = """
    # Configuration template using the v8 layout.
    config-version: 8

    server:
      # Server host/interface to bind to.
      host: ""

      # Server port
      port: 8317

    # Management API settings
    management:
      # Whether to allow remote (non-localhost) management access.
      allow-remote: false

      # Management key.
      secret-key: ""

      disable-control-panel: false

    # Client authentication for the proxy API.
    access:
      # API keys for authentication
      api-keys:
        - "your-api-key-1"
        - "your-api-key-2"
        - "your-api-key-3"

    # credentials:
    #   concurrency:

    oauth:
      auth-dir: "~/.cli-proxy-api"

    """

    @Test func readsTheFreshTemplate() {
        #expect(!HubConfigText.managementEnabled(template))
        #expect(HubConfigText.listensOnAllInterfaces(template))
        #expect(HubConfigText.port(template) == 8317)
        #expect(HubConfigText.clientKeys(template) == ["your-api-key-1", "your-api-key-2", "your-api-key-3"])
    }

    @Test func fullSetupEditKeepsEverythingElse() throws {
        let out = try HubConfigText.apply(.init(managementSecret: "mgmt-synthetic-1", clientKey: "sk-synthetic-client", loopbackOnly: true), to: template)
        #expect(HubConfigText.managementEnabled(out))
        #expect(HubConfigText.value("management", "secret-key", in: out) == "mgmt-synthetic-1")
        #expect(!HubConfigText.listensOnAllInterfaces(out))
        #expect(HubConfigText.value("server", "host", in: out) == "127.0.0.1")
        #expect(HubConfigText.clientKeys(out) == ["sk-synthetic-client"])
        // Untouched lines survive verbatim.
        for kept in ["  allow-remote: false", "  disable-control-panel: false", "  port: 8317", "# credentials:", "  auth-dir: \"~/.cli-proxy-api\"",
                     "  # Management key.", "config-version: 8"] {
            #expect(out.contains(kept), "\(kept)")
        }
        // Applying again changes nothing.
        #expect(try HubConfigText.apply(.init(managementSecret: "mgmt-synthetic-1", clientKey: "sk-synthetic-client", loopbackOnly: true), to: out) == out)
    }

    @Test func keepsRealClientKeysAndExplicitHost() throws {
        let custom = template.replacingOccurrences(of: "\"your-api-key-2\"", with: "\"sk-existing-real\"")
            .replacingOccurrences(of: "host: \"\"", with: "host: \"192.168.1.5\"")
        let out = try HubConfigText.apply(.init(clientKey: "sk-synthetic-client", loopbackOnly: true), to: custom)
        #expect(HubConfigText.clientKeys(out) == ["sk-synthetic-client", "sk-existing-real"])
        #expect(HubConfigText.value("server", "host", in: out) == "192.168.1.5")
        #expect(!HubConfigText.managementEnabled(out))
    }

    @Test func addsMissingBlocksAndKeys() throws {
        let minimal = "config-version: 8\nserver:\n  port: 9000\n"
        let out = try HubConfigText.apply(.init(managementSecret: "m", clientKey: "k", loopbackOnly: true), to: minimal)
        #expect(HubConfigText.value("management", "secret-key", in: out) == "m")
        #expect(HubConfigText.value("server", "host", in: out) == "127.0.0.1")
        #expect(HubConfigText.port(out) == 9000)
        #expect(HubConfigText.clientKeys(out) == ["k"])
        let empty = "access:\n  api-keys: []\n"
        #expect(HubConfigText.clientKeys(try HubConfigText.apply(.init(clientKey: "k"), to: empty)) == ["k"])
        #expect(throws: HubConfigError.self) { try HubConfigText.apply(.init(clientKey: "k"), to: "access:\n  api-keys: [\"a\"]\n") }
    }

    @Test func refusesLayoutsItCannotEditSafely() {
        for bad in ["management: {secret-key: old-secret}\n", "management: &m\n  secret-key: x\n",
                    "management:\n    secret-key: \"\"\n", "management:\n\tsecret-key: \"\"\n",
                    "server:\n  port: 1\nserver:\n  host: \"\"\n", "access: {api-keys: [a]}\n",
                    "  management:\n    secret-key: \"old\"\n  server:\n    port: 8317\n", "# c\n  config-version: 8\n"] {
            #expect(throws: HubConfigError.self, "\(bad)") { try HubConfigText.validate(bad) }
            #expect(throws: HubConfigError.self) { try HubConfigText.apply(.init(managementSecret: "n"), to: bad) }
        }
        #expect(throws: Never.self) { try HubConfigText.validate(template) }
        #expect(throws: Never.self) { try HubConfigText.validate("management:  # comment\n  secret-key: \"\"\n") }
    }

    @Test func nestedKeysWithTheSameNameAreNotTouched() throws {
        let text = "management:\n  secret-key: \"$2a$hashed\"\nplugins:\n  sub:\n    secret-key: \"plugin\"\n"
        #expect(HubConfigText.managementEnabled(text))
        let out = try HubConfigText.apply(.init(managementSecret: "new"), to: text)
        #expect(out.contains("    secret-key: \"plugin\"") && HubConfigText.value("management", "secret-key", in: out) == "new")
    }

    @Test func writeKeepsAPrivateBackupAndMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hubconf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("cliproxyapi.conf").path
        try template.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let backup = try HubConfigText.write("new\n", to: path)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "new\n")
        #expect(try String(contentsOfFile: backup, encoding: .utf8) == template)
        #expect((try FileManager.default.attributesOfItem(atPath: backup)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        // The config now holds keys: never left readable by other users.
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}

/// Read-only check against Homebrew's real template when it is installed on this machine.
@Suite struct HubConfigRealTemplateTests {
    @Test func editsTheInstalledTemplate() throws {
        guard let text = try? String(contentsOfFile: "/opt/homebrew/etc/cliproxyapi.conf.default", encoding: .utf8) else { return }
        #expect(!HubConfigText.managementEnabled(text))
        let out = try HubConfigText.apply(.init(managementSecret: "mgmt-synthetic", clientKey: "sk-synthetic", loopbackOnly: true), to: text)
        #expect(HubConfigText.value("management", "secret-key", in: out) == "mgmt-synthetic")
        #expect(HubConfigText.value("server", "host", in: out) == "127.0.0.1")
        #expect(HubConfigText.clientKeys(out) == ["sk-synthetic"])
        // Only the three owned values and the removed placeholders differ.
        let before = HubConfigText.lines(text), after = HubConfigText.lines(out)
        #expect(before.count - after.count == 3 - 1)
        #expect(Set(after).subtracting(before).count == 3)
    }
}
