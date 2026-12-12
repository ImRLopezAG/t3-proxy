import Foundation
import Testing
@testable import T3ProxyCore

/// Synthetic keys and temp folders only. The Keychain is never touched: storage is injected.
@MainActor @Suite struct HubInferenceKeyTests {
    final class Box { var value: String?; init(_ v: String?) { value = v } }

    @Test func savesBeforeAddingAndKeepsKeyOnSuccess() async throws {
        let box = Box("old"); var sent: String?
        let out = try await HubInferenceKey.provision(generate: { "sk-new" }, save: { box.value = $0 }, restore: { box.value = $0 },
                                                      previous: "old") { key, willWrite in
            #expect(box.value == "sk-new") // already in the Keychain when the hub is asked
            willWrite(); sent = key
        }
        #expect(out == .created && sent == "sk-new" && box.value == "sk-new")
    }

    @Test func restoresPreviousKeyOnDefiniteFailure() async {
        for (error, expected) in [(ProxyError.unauthorized as Error, HubInferenceKey.Failure.rejected),
                                  (ManagementError.locked, .noManagementKey), (ConfigError.stale, .hub), (ProxyError.http(400), .hub)] {
            let box = Box("old")
            await #expect(throws: expected) {
                _ = try await HubInferenceKey.provision(generate: { "sk-new" }, save: { box.value = $0 }, restore: { box.value = $0 },
                                                        previous: "old") { _, _ in throw error }
            }
            #expect(box.value == "old")
        }
        let empty = Box(nil)
        _ = try? await HubInferenceKey.provision(generate: { "sk-new" }, save: { empty.value = $0 }, restore: { empty.value = $0 },
                                                 previous: nil) { _, _ in throw ProxyError.unauthorized }
        #expect(empty.value == nil)
    }

    @Test func keepsKeyWhenTheHubResultIsUnknown() async throws {
        for error in [ProxyError.unreachable, ProxyError.http(502)] {
            let box = Box("old")
            let out = try await HubInferenceKey.provision(generate: { "sk-new" }, save: { box.value = $0 }, restore: { box.value = $0 },
                                                          previous: "old") { _, willWrite in willWrite(); throw error }
            #expect(out == .uncertain && box.value == "sk-new")
        }
    }

    @Test func failureBeforeTheWriteRestoresThePreviousKey() async {
        for error in [ProxyError.unreachable, ProxyError.http(502)] {
            let box = Box("old")
            await #expect(throws: HubInferenceKey.Failure.hub) {
                _ = try await HubInferenceKey.provision(generate: { "sk-new" }, save: { box.value = $0 }, restore: { box.value = $0 },
                                                        previous: "old") { _, _ in throw error }
            }
            #expect(box.value == "old")
        }
    }

    @Test func failedRestoreIsReported() async {
        await #expect(throws: HubInferenceKey.Failure.restoreFailed) {
            _ = try await HubInferenceKey.provision(generate: { "sk-new" }, save: { _ in }, restore: { _ in throw ServiceConnectionError.storage },
                                                    previous: "old") { _, _ in throw ProxyError.unauthorized }
        }
    }

    @Test func keychainFailureSendsNothing() async {
        var called = false
        await #expect(throws: HubInferenceKey.Failure.keychain) {
            _ = try await HubInferenceKey.provision(generate: { "sk-new" }, save: { _ in throw ServiceConnectionError.storage },
                                                    restore: { _ in }, previous: nil) { _, _ in called = true }
        }
        #expect(!called)
    }

    // MARK: T3 Code check with T3 Proxy launchers

    func tempHome() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3key-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func managedLaunchersUseTheKeychainKey() async throws {
        let home = try tempHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = ConnectorSetup(home: URL(fileURLWithPath: home), helper: "/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors",
                                   codex: "/usr/bin/true", claude: "/usr/bin/true", hubPort: 8317)
        _ = try setup.install()
        #expect(T3CodeLocal.isManagedLauncher(home + "/.codex-proxy/t3-codex", kind: .codex))
        #expect(T3CodeLocal.isManagedLauncher(home + "/.claude-proxy/t3-claude", kind: .claude))
        #expect(!T3CodeLocal.isManagedLauncher(home + "/.claude-proxy/t3-claude", kind: .codex))
        #expect(!T3CodeLocal.isManagedLauncher(home + "/missing", kind: .codex))

        let paths = T3CodePaths(home: home), secret = "sk-synthetic-managed-2222"
        let ok = await T3CodeLocal.inspect(paths: paths, managedKey: { secret }) { .digests([T3CodeLocal.digest(secret)]) }
        #expect(ok.problems == 0, "\(ok.checks)")
        #expect(!ok.checks.contains { $0.message.contains(secret) })

        let none = await T3CodeLocal.inspect(paths: paths, managedKey: { nil }) { .digests([]) }
        let keyChecks = none.checks.filter { $0.id.hasSuffix(".key") }
        #expect(keyChecks.count == 2 && keyChecks.allSatisfy { $0.state == .problem && $0.message.contains("has not been created") })

        // A key the profile sets itself wins over the launcher's, so the Keychain key must not be credited.
        let other = "sk-synthetic-profile-3333"
        var toml = try String(contentsOfFile: home + "/.codex-proxy/config.toml", encoding: .utf8)
        toml = toml.replacingOccurrences(of: "env_key = \"CLIPROXY_API_KEY\"", with: "experimental_bearer_token = \"\(other)\"")
        try toml.write(toFile: home + "/.codex-proxy/config.toml", atomically: true, encoding: .utf8)
        try #"{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:8317","ANTHROPIC_AUTH_TOKEN":"\#(other)"}}"#
            .write(toFile: home + "/.claude-proxy/settings.json", atomically: true, encoding: .utf8)
        let own = await T3CodeLocal.inspect(paths: paths, managedKey: { secret }) { .digests([T3CodeLocal.digest(secret)]) }
        let ownKeys = own.checks.filter { $0.id.hasSuffix(".key") }
        #expect(ownKeys.count == 2 && ownKeys.allSatisfy { $0.state == .problem }, "\(own.checks)")
    }

    @Test func recognizesHandEditedLaunchersButNotCustomOnes() throws {
        let home = try tempHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        _ = try ConnectorSetup(home: URL(fileURLWithPath: home), helper: "/app/T3Connectors", codex: "/usr/bin/true", claude: "/usr/bin/true",
                               hubPort: 8317, inferenceKey: .present("sk-synthetic-a")).install()
        let path = home + "/.codex-proxy/t3-codex"
        #expect(T3CodeLocal.isManagedLauncher(path, kind: .codex))
        let exec = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n")[2]
        try "#!/bin/sh\nexport CLIPROXY_API_KEY=\"sk-by-hand\"\n\(exec)\n".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(T3CodeLocal.isManagedLauncher(path, kind: .codex))
        try "#!/bin/sh\nexport CLIPROXY_API_KEY=\"$(cat ~/k)\"\n\(exec)\n".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(!T3CodeLocal.isManagedLauncher(path, kind: .codex))
    }

    /// What the client really gets is the launcher's export, so the check compares that, not the Keychain value.
    @Test func checksTheKeyTheLauncherExports() async throws {
        let home = try tempHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        let inLauncher = "sk-synthetic-launcher-a", inKeychain = "sk-synthetic-keychain-b"
        _ = try ConnectorSetup(home: URL(fileURLWithPath: home), helper: "/app/T3Connectors", codex: "/usr/bin/true", claude: "/usr/bin/true",
                               hubPort: 8317, inferenceKey: .present(inLauncher)).install()
        let paths = T3CodePaths(home: home)
        let status = await T3CodeLocal.inspect(paths: paths, managedKey: { inKeychain }) { .digests([T3CodeLocal.digest(inLauncher)]) }
        let keys = status.checks.filter { $0.id.hasSuffix(".key") }
        #expect(keys.count == 2 && keys.allSatisfy { $0.state != .problem }, "\(status.checks)")
        #expect(!status.checks.contains { $0.message.contains(inLauncher) || $0.message.contains(inKeychain) })
        // Without an export, the Keychain key is what the launcher would use.
        _ = ManagedLauncher.sync(home: URL(fileURLWithPath: home), key: .absent)
        let fallback = await T3CodeLocal.inspect(paths: paths, managedKey: { inKeychain }) { .digests([T3CodeLocal.digest(inLauncher)]) }
        #expect(fallback.checks.filter { $0.id.hasSuffix(".key") }.allSatisfy { $0.state == .problem })
    }
}

@MainActor @Suite struct HubInferenceKeyEnsureTests {
    @Test func createsOnlyWhenNoneIsSaved() async throws {
        var provisioned = 0, readded: [String] = []
        let r = try await HubInferenceKey.ensure(saved: nil, hubDigests: { [] }, readd: { readded.append($0) },
                                                 provision: { provisioned += 1; return .created })
        #expect(r == .created(.created) && provisioned == 1 && readded.isEmpty)
    }

    @Test func leavesAKeyTheHubAlreadyHas() async throws {
        let key = "sk-synthetic-ensure-1"
        var calls = 0
        let r = try await HubInferenceKey.ensure(saved: key, hubDigests: { [T3CodeLocal.digest(key)] },
                                                 readd: { _ in calls += 1 }, provision: { calls += 1; return .created })
        #expect(r == .present && calls == 0)
    }

    @Test func addsTheSameKeyBackWhenTheHubLostIt() async throws {
        let key = "sk-synthetic-ensure-2"
        var readded: [String] = [], provisioned = 0
        let r = try await HubInferenceKey.ensure(saved: key, hubDigests: { [] }, readd: { readded.append($0) },
                                                 provision: { provisioned += 1; return .created })
        #expect(r == .readded && readded == [key] && provisioned == 0)
        // Someone else added it between the read and the write.
        let race = try await HubInferenceKey.ensure(saved: key, hubDigests: { [] }, readd: { _ in throw RoutingError.invalidKey },
                                                    provision: { .created })
        #expect(race == .present)
    }

    @Test func hubFailuresPropagateWithoutReplacingTheKey() async {
        var provisioned = 0
        await #expect(throws: HubInferenceKey.Failure.rejected) {
            _ = try await HubInferenceKey.ensure(saved: "sk-synthetic-ensure-3", hubDigests: { throw HubInferenceKey.Failure.rejected },
                                                 readd: { _ in }, provision: { provisioned += 1; return .created })
        }
        #expect(provisioned == 0)
    }
}
