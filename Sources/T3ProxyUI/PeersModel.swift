import Foundation
import Combine
import T3ProxyCore

/// Installs the front-door agent, writes its non-secret config from the fallback peer, pulls the peer
/// access key into the Keychain, and reads the agent's status file.
@MainActor public final class PeersModel: ObservableObject {
    @Published public private(set) var status: FrontDoorStatus?
    @Published public private(set) var error: String?

    private let store: PeerStore
    private let supportDir: URL, launchAgents: URL
    private let executable: String
    private let launchctl: ProxyDeckCommandRunner
    private let ssh: any PeerSSHRunning
    private let saveKey: @Sendable (UUID, String) throws -> Void

    public init(store: PeerStore = PeerStore(), supportDir: URL = HealthSnapshot.defaultDirectory,
                launchAgents: URL = FrontDoorAgent.defaultLaunchAgentsDirectory,
                executable: String = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("T3Connectors").path ?? "",
                launchctl: @escaping ProxyDeckCommandRunner = ProxyDeckRetirement.run, ssh: any PeerSSHRunning = SystemPeerSSHRunner(),
                saveKey: @escaping @Sendable (UUID, String) throws -> Void = { id, key in
                    try ConnectorCredentialStore(account: FrontDoorAgent.keyAccount(id)).save(ConnectorCredential(accessToken: key))
                }) {
        self.store = store; self.supportDir = supportDir; self.launchAgents = launchAgents; self.executable = executable
        self.launchctl = launchctl; self.ssh = ssh; self.saveKey = saveKey
    }

    /// Writes the config first so the agent starts with it, then installs the LaunchAgent.
    @discardableResult public func installAgent(hubPort: Int = HubPort.current()) -> Bool {
        do {
            try writeConfig(hubPort: hubPort)
            guard try FrontDoorAgent.install(executable: executable, launchAgents: launchAgents, runner: launchctl) else {
                error = "The front door could not be started."; return false
            }
            error = nil; return true
        } catch { self.error = "The front door could not be installed."; return false }
    }

    public func removeAgent() { FrontDoorAgent.remove(launchAgents: launchAgents, runner: launchctl) }

    public func writeConfig(hubPort: Int = HubPort.current(), keyUpdatedAt: Date? = nil) throws {
        let previous = FrontDoorAgent.readConfig(in: supportDir)
        try FrontDoorAgent.writeConfig(FrontDoorConfig(hubPort: hubPort, peer: store.fallbackPeer, keyUpdatedAt: keyUpdatedAt ?? previous?.keyUpdatedAt), in: supportDir)
    }

    /// Pulls the fallback peer's access key into the Keychain and tells the agent to re-read it.
    @discardableResult public func pullKey(for peer: Peer, hubPort: Int = HubPort.current()) async -> Bool {
        do {
            let key = try await PeerKeyPull.run(peer, runner: ssh)
            do { try saveKey(peer.id, key) } catch { throw PeerKeyPullError.storage }
            try writeConfig(hubPort: hubPort, keyUpdatedAt: Date())
            error = nil; return true
        } catch let e as PeerKeyPullError { error = e.localizedDescription; return false }
        catch { self.error = "The front door settings could not be saved."; return false }
    }

    public func refreshStatus() { status = FrontDoorAgent.readStatus(in: supportDir) }
}
