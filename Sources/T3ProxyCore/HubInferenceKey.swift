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
    /// Saves `key` as the launchers' hub key (setup that wrote it into the hub's config itself).
    public static func save(_ key: String) throws { try store().save(.init(accessToken: key)) }

    /// The saved key, or nil when none is saved or the Keychain can't be read.
    public static func load() -> String? {
        guard let token = (try? store().load())?.accessToken, !token.isEmpty else { return nil }
        return token
    }

    public static var exists: Bool { load() != nil }

    /// The saved key for the launchers. Only a confirmed "no item" is `absent`; a failed read, an empty value or a
    /// value a launcher can't carry is `unreadable`, so callers leave the launchers as they are.
    public static func state() -> HubKeyState { state(read: { try store().load() }) }

    static func state(read: () throws -> ConnectorCredential?) -> HubKeyState {
        do {
            guard let token = try read()?.accessToken else { return .absent }
            return ManagedLauncher.isEmbeddable(token) ? .present(token) : .unreadable
        } catch { return .unreadable }
    }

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

extension HubInferenceKey {
    public enum EnsureResult: Sendable, Equatable {
        /// The saved key is already one of the hub's client keys.
        case present
        /// No key was saved; a new one was created (see `Outcome`).
        case created(Outcome)
        /// The saved key was missing from the hub and was added back unchanged.
        case readded
    }

    /// Makes sure T3 Proxy's launchers have a key the hub accepts: creates one when none is saved, and adds the
    /// saved key back when the hub no longer lists it. The saved key is never replaced here.
    @MainActor static func ensure(saved: String?, hubDigests: () async throws -> Set<Data>,
                                  readd: (String) async throws -> Void,
                                  provision: () async throws -> Outcome) async throws -> EnsureResult {
        guard let saved else { return .created(try await provision()) }
        if try await hubDigests().contains(T3CodeLocal.digest(saved)) { return .present }
        do { try await readd(saved) } catch RoutingError.invalidKey { return .present } // added meanwhile
        return .readded
    }
}

@MainActor
extension Monitor {
    /// See `HubInferenceKey.ensure`. Never sends a missing or rejected management key.
    public func ensureHubInferenceKey() async throws -> HubInferenceKey.EnsureResult {
        guard hasKey, management == .connected else { throw HubInferenceKey.Failure.noManagementKey }
        let saved = await Task.detached { HubInferenceKey.load() }.value
        return try await HubInferenceKey.ensure(saved: saved, hubDigests: {
            switch await self.t3CodeHubKeys() {
            case .digests(let set): return set
            case .noKey: throw HubInferenceKey.Failure.noManagementKey
            case .rejected: throw HubInferenceKey.Failure.rejected
            case .failed: throw HubInferenceKey.Failure.hub
            }
        }, readd: { key in
            do {
                try await self.management { client, mk in
                    let revision = try await client.routingConfig(key: mk).revision
                    try await client.changeClientKey(.add(key), revision: revision, key: mk)
                }
            } catch RoutingError.invalidKey { throw RoutingError.invalidKey }
            catch ManagementError.locked { throw HubInferenceKey.Failure.noManagementKey }
            catch ProxyError.unauthorized { throw HubInferenceKey.Failure.rejected }
            catch { throw HubInferenceKey.Failure.hub }
        }, provision: { try await self.provisionHubInferenceKey() })
    }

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
