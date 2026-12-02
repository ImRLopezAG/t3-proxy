import Foundation
import os

/// The client key T3 Proxy's own launchers (`t3-codex`, `t3-claude`) hand to Codex Proxy and Claude Proxy.
/// It lives only in the Keychain; nothing here returns it to UI.
public enum HubInferenceKey {
    public static let account = "hub-inference"

    public enum Outcome: Sendable, Equatable {
        /// The hub confirmed the new key and it is in the Keychain.
        case created
        /// The hub may or may not have the key (timeout, connection lost). The Keychain keeps it; nothing is retried.
        case uncertain
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case noManagementKey, rejected, keychain, hub
        /// The hub refused the new key and the previous Keychain value couldn't be put back.
        case restoreFailed
        public var errorDescription: String? {
            switch self {
            case .noManagementKey: "Set the management key in Settings → CLIProxyAPI → Connection first."
            case .rejected: "The hub rejected the management key."
            case .keychain: "The key could not be saved in the Keychain. Nothing was sent to the hub."
            case .hub: "The hub did not add the key. Nothing changed."
            case .restoreFailed: "The hub did not add the key, and the previous key couldn't be put back in the Keychain. Create a new key before starting new proxy sessions."
            }
        }
    }

    static func store() -> ConnectorCredentialStore { .init(account: account) }

    /// The saved key, or nil when none is saved or the Keychain can't be read.
    public static func load() -> String? {
        guard let token = (try? store().load())?.accessToken, !token.isEmpty else { return nil }
        return token
    }

    public static var exists: Bool { load() != nil }

    /// Generates a key, keeps it in the Keychain, then adds it to the hub's client keys.
    /// The Keychain is written first so a key the hub might have accepted is never lost; on a definite
    /// hub failure the previous Keychain value is put back. An older key stays in the hub's list.
    @MainActor static func provision(
        generate: () throws -> String = ClientKeyGenerator.generate,
        save: (String) throws -> Void = { try store().save(.init(accessToken: $0)) },
        restore: (String?) throws -> Void = { prior in
            if let prior { try store().save(.init(accessToken: prior)) } else { try store().remove() }
        },
        previous: String? = load(),
        addToHub: (String, _ willWrite: @escaping @Sendable () -> Void) async throws -> Void
    ) async throws -> Outcome {
        let key = try generate()
        do { try save(key) } catch { throw Failure.keychain }
        let sent = OSAllocatedUnfairLock(initialState: false)
        do {
            try await addToHub(key) { sent.withLock { $0 = true } }
            return .created
        } catch {
            // Only a write that may have reached the hub is ambiguous; anything before it is a definite failure.
            if sent.withLock({ $0 }) {
                switch error {
                case ProxyError.unreachable: return .uncertain
                case ProxyError.http(let code) where code >= 500 || code == 0: return .uncertain
                default: break
                }
            }
            do { try restore(previous) } catch { throw Failure.restoreFailed }
            switch error {
            case ManagementError.locked: throw Failure.noManagementKey
            case ProxyError.unauthorized: throw Failure.rejected
            default: throw Failure.hub
            }
        }
    }
}

@MainActor
extension Monitor {
    /// Creates a fresh hub client key for T3 Proxy's launchers. See `HubInferenceKey.provision`.
    public func provisionHubInferenceKey() async throws -> HubInferenceKey.Outcome {
        guard hasKey else { throw HubInferenceKey.Failure.noManagementKey }
        // Read the revision before generating anything: a hub that can't answer leaves the Keychain untouched.
        let revision: String
        do { revision = try await management { try await $0.routingConfig(key: $1).revision } }
        catch ManagementError.locked { throw HubInferenceKey.Failure.noManagementKey }
        catch ProxyError.unauthorized { throw HubInferenceKey.Failure.rejected }
        catch { throw HubInferenceKey.Failure.hub }
        let previous = await Task.detached { HubInferenceKey.load() }.value
        return try await HubInferenceKey.provision(previous: previous) { key, willWrite in
            try await self.management { client, mk in
                try await client.changeClientKey(.add(key), revision: revision, key: mk, willWrite: willWrite)
            }
        }
    }
}
