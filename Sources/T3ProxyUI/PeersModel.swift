import Foundation
import AppKit
import Combine
import T3ProxyCore

/// The fallback status row for one peer, from the agent's `front-door-status.json`.
public enum FallbackRow: Equatable, Sendable {
    case off, connecting, reachable, unreachable, keyRejected
    public init(peer: Peer, status: FrontDoorStatus?) {
        guard peer.fallbackEnabled else { self = .off; return }
        guard let status else { self = .connecting; return }
        if status.keyGated { self = .keyRejected }
        else if status.reachable { self = .reachable }
        else if status.tunnel == .down { self = .unreachable }
        else { self = .connecting }
    }
    public var title: String {
        switch self {
        case .off: "Off"
        case .connecting: "Connecting"
        case .reachable: "Reachable"
        case .unreachable: "Unreachable (retrying)"
        case .keyRejected: "Peer key rejected"
        }
    }
    public var symbol: String {
        switch self {
        case .off: "circle.dashed"
        case .connecting: "arrow.triangle.2.circlepath"
        case .reachable: "checkmark.circle"
        case .unreachable: "exclamationmark.triangle"
        case .keyRejected: "key.slash"
        }
    }
}

/// Peers, their connection tests, borrowing (front-door agent, key pull, status file), lending this Mac's hub,
/// remote sign-in on a peer, and peer login health. No key material is ever held in a property.
@MainActor public final class PeersModel: ObservableObject {
    @Published public private(set) var status: FrontDoorStatus?
    @Published public private(set) var error: String?
    @Published public private(set) var peers: [Peer] = []
    /// Shown under the add-peer form.
    @Published public private(set) var formError: String?
    @Published public private(set) var testResults: [UUID: String] = [:]
    @Published public private(set) var testing: Set<UUID> = []
    /// A failed key pull's instruction, shown inline under the borrow toggle.
    @Published public private(set) var borrowErrors: [UUID: String] = [:]
    @Published public private(set) var borrowing: Set<UUID> = []
    /// This Mac lends its hub to peers while the peer access key file exists.
    @Published public private(set) var lending = false
    @Published public private(set) var lendingBusy = false
    @Published public private(set) var lendingError: String?
    @Published public private(set) var remoteLogin: RemoteLoginState = .idle
    @Published public private(set) var remoteLoginPeer: UUID?
    @Published public private(set) var remoteLoginProvider: RemoteLoginProvider?

    private let store: PeerStore
    private let supportDir: URL, launchAgents: URL
    private let executable: String
    private let launchctl: ProxyDeckCommandRunner
    private let ssh: any PeerSSHRunning
    private let saveKey: @Sendable (UUID, String) throws -> Void
    private let localAuthDir: @Sendable () -> URL
    private var changeHubKey: @MainActor (ClientKeyChange) async throws -> Void
    private let openURL: @MainActor (URL) -> Void
    private var session: RemoteLoginSession?

    public init(store: PeerStore = PeerStore(), supportDir: URL = HealthSnapshot.defaultDirectory,
                launchAgents: URL = FrontDoorAgent.defaultLaunchAgentsDirectory,
                executable: String = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("T3Connectors").path ?? "",
                launchctl: @escaping ProxyDeckCommandRunner = ProxyDeckRetirement.run, ssh: any PeerSSHRunning = SystemPeerSSHRunner(),
                saveKey: @escaping @Sendable (UUID, String) throws -> Void = { id, key in
                    try ConnectorCredentialStore(account: FrontDoorAgent.keyAccount(id)).save(ConnectorCredential(accessToken: key))
                },
                localAuthDir: @escaping @Sendable () -> URL = { AuthDirScanner.installedAuthDirectory() },
                changeHubKey: (@MainActor (ClientKeyChange) async throws -> Void)? = nil,
                openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.store = store; self.supportDir = supportDir; self.launchAgents = launchAgents; self.executable = executable
        self.launchctl = launchctl; self.ssh = ssh; self.saveKey = saveKey; self.localAuthDir = localAuthDir
        self.changeHubKey = changeHubKey ?? { _ in throw ManagementError.locked }
        self.openURL = openURL
        reload()
    }

    /// Points hub client-key changes at a monitor's management client; each change re-reads the config revision.
    public func connect(_ monitor: Monitor) {
        changeHubKey = { [weak monitor] change in
            guard let monitor else { throw ManagementError.locked }
            try await monitor.management { client, key in
                let revision = try await client.routingConfig(key: key).revision
                try await client.changeClientKey(change, revision: revision, key: key)
            }
        }
    }

    public func reload() {
        peers = store.load()
        lending = FileManager.default.fileExists(atPath: PeerAccessKey.url(in: supportDir).path)
        refreshStatus()
    }

    // MARK: Peers

    /// Validated by `Peer`; on failure the reason is shown and nothing is saved. Adding a peer starts health checks.
    @discardableResult
    public func addPeer(name: String, host: String, user: String, cliproxyapiPath: String = Peer.defaultCLIProxyAPIPath,
                        t3ConnectorsPath: String = Peer.defaultT3ConnectorsPath, peerHubPort: String = String(HubPort.defaultPort)) -> Bool {
        do {
            guard let port = Int(peerHubPort.trimmingCharacters(in: .whitespaces)) else { throw PeerError.invalidPort }
            let peer = try Peer(name: name, host: host.trimmingCharacters(in: .whitespaces), user: user.trimmingCharacters(in: .whitespaces),
                                cliproxyapiPath: cliproxyapiPath, t3ConnectorsPath: t3ConnectorsPath, peerHubPort: port)
            try store.upsert(peer)
            formError = nil
            reload()
            startHealthPolling()
            return true
        } catch {
            formError = (error as? LocalizedError)?.errorDescription ?? "The peer could not be saved."
            return false
        }
    }

    public func clearFormError() { formError = nil }

    /// Removing the fallback peer turns borrowing off; the agent stays installed as a pass-through.
    public func removePeer(_ id: UUID) {
        let wasFallback = store.fallbackPeer?.id == id
        store.remove(id)
        testResults[id] = nil; borrowErrors[id] = nil
        if wasFallback { try? writeConfig() }
        reload()
        if peers.isEmpty { stopHealthPolling() }
        // A removed peer's last report must not keep its login alerts firing.
        if peers.isEmpty || health.result?.peerID == id { health = PeerHealthTracker() }
    }

    public static func message(for result: PeerConnectionResult) -> String {
        switch result {
        case .reachable(let raw): "Reachable. The peer runs T3 Proxy \(version(raw))."
        case .sshRefused: "SSH refused. Check the SSH user and that Remote Login is on for it on the peer."
        case .hostKeyUnknown: "Host key unknown. Connect once with ssh in Terminal to trust the peer, then test again."
        case .peerT3Missing: "Peer T3 Proxy missing or too old. Install or update T3 Proxy on the peer."
        case .unreachable(let why): why
        }
    }
    private static func version(_ raw: String) -> String {
        struct V: Decodable { let version: String }
        return (try? JSONDecoder().decode(V.self, from: Data(raw.utf8)))?.version ?? "(unknown version)"
    }

    public func testConnection(_ peer: Peer) async {
        guard !testing.contains(peer.id) else { return }
        testing.insert(peer.id); testResults[peer.id] = nil
        defer { testing.remove(peer.id) }
        testResults[peer.id] = Self.message(for: await PeerConnectionTest.run(peer, runner: ssh))
    }

    // MARK: Borrowing

    /// On: mark the peer, pull its key (a failed pull reverts the toggle and shows the instruction), write the config, install the agent.
    /// Off: clear the peer from the config; the agent stays installed as a plain pass-through.
    public func setBorrow(_ on: Bool, for peer: Peer) async {
        guard !borrowing.contains(peer.id) else { return }
        borrowing.insert(peer.id); borrowErrors[peer.id] = nil
        defer { borrowing.remove(peer.id); reload() }
        if on {
            do { try store.setFallback(true, for: peer.id) } catch { borrowErrors[peer.id] = "The setting could not be saved."; return }
            guard let current = store.fallbackPeer, await pullKey(for: current) else {
                try? store.setFallback(false, for: peer.id)
                borrowErrors[peer.id] = error ?? "Could not get the peer access key."
                error = nil
                return
            }
            installAgent()
        } else {
            try? store.setFallback(false, for: peer.id)
            do { try writeConfig() } catch { borrowErrors[peer.id] = "The front door settings could not be saved."; return }
            ensureAgentInstalled()
        }
    }

    /// Installs the agent unless its plist is already present. Called by proxy client setup and when borrowing is turned off.
    public func ensureAgentInstalled(hubPort: Int = HubPort.current()) {
        guard agentInstalled else { installAgent(hubPort: hubPort); return }
        hubPortChanged(hubPort)
    }

    /// Writes a changed hub port to an installed agent's config; the agent then restarts on the new port.
    public func hubPortChanged(_ hubPort: Int) {
        guard agentInstalled, FrontDoorAgent.readConfig(in: supportDir)?.hubPort != hubPort else { return }
        try? writeConfig(hubPort: hubPort)
    }

    private var agentInstalled: Bool { FileManager.default.fileExists(atPath: FrontDoorAgent.plistURL(in: launchAgents).path) }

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

    public func refreshStatus() { let next = FrontDoorAgent.readStatus(in: supportDir); if next != status { status = next } }

    public func fallbackRow(for peer: Peer) -> FallbackRow { FallbackRow(peer: peer, status: status) }

    // MARK: Lending

    /// On: mint a peer access key, store it 0600, add it to the hub's client keys. Off: remove it from the hub, delete the file.
    public func setLending(_ on: Bool) async {
        guard !lendingBusy, on != lending else { return }
        lendingBusy = true; lendingError = nil
        defer { lendingBusy = false; reload() }
        if on {
            let key = PeerAccessKey.mint()
            do {
                try PeerAccessKey.store(key, directory: supportDir)
                try await changeHubKey(.add(key))
            } catch {
                try? PeerAccessKey.remove(directory: supportDir)
                lendingError = Self.lendingMessage(error)
            }
        } else {
            do {
                // The file goes only after the hub dropped the key; an unreadable file stays, and lending stays on.
                let key = try PeerAccessKey.readForRevocation(directory: supportDir)
                try await changeHubKey(.removeKey(key))
                try PeerAccessKey.remove(directory: supportDir)
            } catch { lendingError = Self.lendingMessage(error) }
        }
    }

    private static func lendingMessage(_ e: Error) -> String {
        switch e {
        case ManagementError.locked: "No accepted management key. Check Settings → CLIProxyAPI → Connection."
        case ProxyError.unauthorized: "The proxy rejected the management key."
        case ProxyError.unreachable: "The proxy isn't reachable."
        case ConfigError.stale: "The hub config changed meanwhile. Try again."
        case PeerAccessKeyError.storage: "The peer access key file could not be written."
        case PeerAccessKeyError.missing, PeerAccessKeyError.insecure: "The peer access key file could not be read, so the key was not revoked."
        default: "The hub's client keys could not be changed."
        }
    }

    // MARK: Remote login

    /// Runs the provider's login on the peer. The sign-in page opens only after the session validated its URL.
    public func startRemoteLogin(_ peer: Peer, provider: RemoteLoginProvider) {
        if let session, !session.state.isTerminal { return }
        remoteLoginPeer = peer.id; remoteLoginProvider = provider; remoteLogin = .starting
        let s = RemoteLoginSession(peer: peer, provider: provider, runner: ssh) { [weak self] state in
            Task { @MainActor in self?.remoteLoginChanged(state) }
        }
        session = s
        s.start()
    }

    private func remoteLoginChanged(_ state: RemoteLoginState) {
        let alreadyOpen: Bool = if case .awaitingBrowser = remoteLogin { true } else { false }
        remoteLogin = state
        if case .awaitingBrowser(let url, _) = state, !alreadyOpen { openURL(url) }
        if case .succeeded = state { Task { await refreshHealth() } }
    }

    @discardableResult public func submitRemoteCallback(_ raw: String) -> Bool { session?.submitCallback(raw) ?? false }
    public func cancelRemoteLogin() { session?.cancel() }
    public func resetRemoteLogin() {
        guard session?.state.isTerminal ?? true else { return }
        session = nil; remoteLogin = .idle; remoteLoginPeer = nil; remoteLoginProvider = nil
    }

    // MARK: Peer health

    public static let shared = PeersModel()
    public static let healthEvery: TimeInterval = 30 * 60

    /// The last peer report (kept, marked stale, when a later check fails) and when it was taken.
    @Published public private(set) var health = PeerHealthTracker()
    @Published public private(set) var checkingHealth = false
    private var polling: Task<Void, Never>?

    /// The peer whose logins are checked: the fallback peer, else the first one configured.
    public var healthPeer: Peer? { store.fallbackPeer ?? store.load().first }

    /// Checks now, then every 30 minutes while a peer is configured.
    public func startHealthPolling() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.healthPeer != nil else { break }
                await self.refreshHealth()
                try? await Task.sleep(for: .seconds(Self.healthEvery))
            }
            self?.polling = nil
        }
    }

    public func stopHealthPolling() { polling?.cancel(); polling = nil }

    /// On-demand check of the peer's logins and of duplicates with this Mac.
    public func refreshHealth() async {
        guard let peer = healthPeer, !checkingHealth else { return }
        checkingHealth = true
        defer { checkingHealth = false }
        let dir = localAuthDir()
        do { health.record(try await PeerReport.fetch(peer, localAuthDir: dir, runner: ssh), at: Date()) }
        catch { health.record(error, peer: peer, at: Date()) }
    }
}
