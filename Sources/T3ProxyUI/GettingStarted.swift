import SwiftUI
import AppKit
import Combine
import T3ProxyCore

/// T3 Code setup state for the checklists: the hub key in the Keychain and T3 Code's proxy providers.
/// Read off the main thread on refresh (launch, Setup pane, after setup actions), never per render.
@MainActor public final class ProxySetupStatus: ObservableObject {
    public static let shared = ProxySetupStatus()
    /// nil until first read.
    @Published private(set) var hasHubKey: Bool?
    /// nil when T3 Code isn't installed (or not read yet); then these steps don't apply.
    @Published private(set) var providers: Bool?
    init(hubKey: Bool? = nil, providers: Bool? = nil) { hasHubKey = hubKey; self.providers = providers }
    /// What the last automatic key check did, for the Setup section. Never contains the key.
    @Published private(set) var autoNote: String?
    private var attemptedEpoch: Int?
    /// Every hub-key change (automatic check, Create Key, hub configuration) runs here one at a time, so two of
    /// them can never provision against the same revision and undo each other.
    private var tail: Task<Void, Never> = Task {}
    func exclusive<T: Sendable>(_ op: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        let run = Task { @MainActor () -> Result<T, Error> in
            await previous.value
            if Task.isCancelled { return .failure(CancellationError()) } // cancelled while queued: never starts
            do { return .success(try await op()) } catch { return .failure(error) }
        }
        tail = Task { _ = await run.value }
        return try await withTaskCancellationHandler { try await run.value.get() } onCancel: { run.cancel() }
    }
    private var watcher: AnyCancellable?

    /// Ensures the hub key whenever the management key becomes usable (launch, new key, hub back up).
    public func start(monitor: Monitor) {
        watcher = monitor.$management.removeDuplicates().sink { [weak self, weak monitor] state in
            guard state == .connected, let self, let monitor else { return }
            Task { @MainActor in await self.ensureKey(monitor) }
        }
    }

    /// Creates or re-registers the hub key when a T3 Proxy launcher needs it. Without `force`, runs at most once per
    /// management key, and only when T3 Code actually uses T3 Proxy's launchers (hand-made setups are left alone).
    /// Returns a sentence for the UI, or nil when nothing was needed or possible.
    @discardableResult
    func ensureKey(_ monitor: Monitor, force: Bool = false) async -> String? {
        guard monitor.management == .connected, force || attemptedEpoch != monitor.keyEpoch else { return nil }
        attemptedEpoch = monitor.keyEpoch // claimed before the first suspension
        let needed = await Task.detached(priority: .utility) { T3CodeLocal.managedLauncherInUse() }.value
        guard needed || force else { return nil }
        let note: String?
        do {
            switch try await exclusive({ try await monitor.ensureHubInferenceKey() }) {
            case .present: note = nil
            case .created(.created): note = "Created a hub key for Codex Proxy and Claude Proxy and saved it in the Keychain."
            case .created(.uncertain): note = "Created a hub key, but the hub didn't confirm it. It's saved in the Keychain; Check Now shows whether the hub accepted it."
            case .readded: note = "The hub had lost T3 Proxy's key, so it was added back."
            }
        } catch {
            note = "Couldn't set up the hub key automatically: " + ((error as? LocalizedError)?.errorDescription ?? "unknown error.")
        }
        if let note { autoNote = note }
        await refresh()
        return note
    }

    /// Re-reads the setup state. Every hub-key change (Create/Replace Key, Save Inference Key, the automatic check,
    /// provider setup) ends here, as does launch, so this is also where the launchers pick up the current key.
    public func refresh() async {
        let keyRun = syncLaunchers()
        let providers = await Task.detached(priority: .utility) { T3CodeLocal.proxyProvidersInstalled() }.value
        if case .present = await keyRun.value { hasHubKey = true } else { hasHubKey = false }
        self.providers = providers
    }

    private var keyTail: Task<HubKeyState, Never>?
    /// Reads the hub key once and rewrites T3 Proxy's launchers to export it. Runs one at a time, each reading the key
    /// when it starts, so the last request is the last written and an older read never overwrites a newer key.
    private func syncLaunchers() -> Task<HubKeyState, Never> {
        let previous = keyTail
        let run = Task.detached(priority: .utility) { () -> HubKeyState in
            _ = await previous?.value
            let state = HubInferenceKey.state()
            ManagedLauncher.sync(home: FileManager.default.homeDirectoryForCurrentUser, key: state)
            return state
        }
        keyTail = run
        return run
    }
}

/// Opens Settings → Setup once after install (or after an update that added setup steps) when something is missing.
@MainActor public func openSetupGuideIfNeeded(monitor: Monitor, show: @escaping () -> Void) {
    let shownKey = "onboarding.setupGuide.v3"
    guard !UserDefaults.standard.bool(forKey: shownKey) else { return }
    Task { @MainActor in
        await monitor.refresh()
        await ProxySetupStatus.shared.refresh()
        let content = PanelContent(reachability: monitor.reachability, management: monitor.management,
                                   endpoint: monitor.endpointLabel, accounts: [], updatedAt: nil)
        UserDefaults.standard.set(true, forKey: shownKey)
        guard SetupChecklist(content, t3Connected: false, recorder: .off).needsSetup else { return }
        SettingsRouter.shared.pane = .gettingStarted
        show()
    }
}

/// Opens Settings → Setup from outside the UI module (status-item menu).
@MainActor public func routeToSetupGuide() { SettingsRouter.shared.pane = .gettingStarted }

/// What a new install still needs. Built from live state; nothing here runs a command or reads a key.
struct SetupChecklist: Equatable {
    var endpoint: String
    var hubLive: Bool
    var hubChecking: Bool
    var management: ManagementState
    var t3Connected: Bool
    /// The usage recorder's real state (optional step), not just its switch.
    var recorder: RecorderCheck

    /// T3 Proxy's hub key in the Keychain (nil: not read yet).
    var hubKey: Bool?
    /// T3 Code's Codex Proxy / Claude Proxy instances (nil: T3 Code not installed, or not read yet).
    var providers: Bool?

    var keyOK: Bool { management == .connected }
    /// The T3 Code steps apply only when T3 Code is installed.
    var t3Steps: Bool { providers != nil }
    /// The panel shows the guide until the required steps pass.
    var needsSetup: Bool { !hubLive || !keyOK || (t3Steps && (hubKey == false || providers == false)) }

    @MainActor init(_ c: PanelContent, t3Connected: Bool, recorder: RecorderCheck = recorderCheck(),
                    status: ProxySetupStatus = .shared) {
        endpoint = c.endpoint; hubLive = c.reachability == .live; hubChecking = c.reachability == .unknown
        management = c.management; self.t3Connected = t3Connected; self.recorder = recorder
        hubKey = status.hasHubKey; providers = status.providers
    }

    var hubKeyDetail: String {
        if hubKey == true { return "Saved in Keychain" }
        return keyOK ? "Not created · Set Up Providers creates it" : "Needs the management key first"
    }
    var providersDetail: String {
        providers == true ? "Codex Proxy and Claude Proxy are in T3 Code" : "Not set up · one click in Setup"
    }

    var keyDetail: String {
        switch management {
        case .connected: "Accepted by the hub"
        case .noKey: hubLive ? "Not set" : "Waiting for the hub"
        case .rejected: "Rejected — enter a new key"
        case .failed(let m): m
        }
    }
}

enum RecorderCheck: Equatable { case off, recording, otherApp, attention(String) }

/// Green only while records are actually being saved; a switched-on recorder that can't record says why.
@MainActor func recorderCheck(_ m: UsageRecorderModel = .shared) -> RecorderCheck {
    if UsageRecorder.otherRecorderPresent() { return .otherApp }
    guard m.enabled else { return .off }
    switch m.status {
    case .recording: return .recording
    case .off, .waitingForHub: return .attention("Waiting for the hub")
    case .blockedByOtherRecorder: return .otherApp
    case .statisticsDisabled: return .attention("Turn on the hub's usage statistics")
    case .keyRejected: return .attention("Management key rejected")
    case .unsupported: return .attention("This hub has no usage queue")
    case .failed(let m): return .attention(m)
    }
}

enum CheckState { case ok, missing, optional, checking }

struct CheckRow: View {
    let state: CheckState
    let title: String
    let detail: String
    var button: String?
    var action: (() -> Void)?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon.frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let button, let action {
                Button(button, action: action).buttonStyle(.bordered).controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder private var icon: some View {
        switch state {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .missing: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .optional: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        case .checking: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        }
    }
}

/// Compact checklist for the panel's Overview (fits the 360-pt panel; no scroll view, no new window).
struct SetupGuideCard: View {
    let list: SetupChecklist
    let openSettings: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Getting started", systemImage: "list.bullet.clipboard").font(.headline)
                Spacer()
                Button("Open Setup…") { open(.gettingStarted) }.buttonStyle(.borderless).font(.caption)
            }
            CheckRow(state: list.hubLive ? .ok : list.hubChecking ? .checking : .missing,
                     title: "Hub running on \(list.endpoint)",
                     detail: list.hubLive ? "CLIProxyAPI answers" : "Setup installs and starts it for you",
                     button: list.hubLive ? nil : "Set Up…", action: { open(.gettingStarted) })
            CheckRow(state: list.keyOK ? .ok : .missing, title: "Management key", detail: list.keyDetail,
                     button: list.keyOK ? nil : "Set Up…", action: { open(.gettingStarted) })
            if list.t3Steps {
                CheckRow(state: list.hubKey == true ? .ok : .missing, title: "Hub key for T3 Code", detail: list.hubKeyDetail,
                         button: list.hubKey == true ? nil : "Create…", action: { open(.gettingStarted) })
                CheckRow(state: list.providers == true ? .ok : .missing, title: "T3 Code providers", detail: list.providersDetail,
                         button: list.providers == true ? nil : "Set Up…", action: { open(.gettingStarted) })
            }
            CheckRow(state: list.t3Connected ? .ok : .optional, title: "T3 Code connected",
                     detail: list.t3Connected ? "Threads tab is live" : "Optional · for the Threads tab",
                     button: list.t3Connected ? nil : "Connect…", action: { open(.t3code) })
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
    private func open(_ p: SettingsPane) { SettingsRouter.shared.pane = p; openSettings() }
}

/// Settings → Getting Started. Instructions only; the app never runs shell commands.
struct GettingStartedPane: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var t3 = T3CodeModel.shared()
    @ObservedObject private var router = SettingsRouter.shared
    @ObservedObject private var recorder = UsageRecorderModel.shared
    @ObservedObject private var setupStatus = ProxySetupStatus.shared

    var body: some View {
        let content = PanelContent(reachability: monitor.reachability, management: monitor.management,
                                   endpoint: monitor.endpointLabel, accounts: [], updatedAt: nil)
        Form {
            SetupWizardSection(monitor: monitor)
            GettingStartedSections(list: SetupChecklist(content, t3Connected: t3.status.isConnected),
                                   port: monitor.endpoint.port, monitor: monitor) { router.pane = $0 }
            Section("Use the hub from a terminal") { DisclosureGroup("Snippets") { ClientSetupSnippets(base: monitor.endpoint.base.absoluteString) } }
        }
            .formStyle(.grouped)
            .navigationTitle("Getting Started")
            .task { await setupStatus.refresh() }
            .toolbar {
                ToolbarItem {
                    Button { Task { await monitor.refresh(); await setupStatus.refresh() } } label: { Label("Check Now", systemImage: "arrow.clockwise") }
                        .disabled(monitor.refreshing)
                }
            }
    }
}

/// Shared by the pane and its offscreen still.
struct GettingStartedSections: View {
    let list: SetupChecklist
    let port: Int
    var monitor: Monitor? = nil
    let go: (SettingsPane) -> Void
    var body: some View {
        Section {
            CheckRow(state: list.hubLive ? .ok : list.hubChecking ? .checking : .missing,
                     title: "Hub running on \(list.endpoint)", detail: list.hubLive ? "CLIProxyAPI answers" : "Nothing answers yet")
            CheckRow(state: list.keyOK ? .ok : .missing, title: "Management key", detail: list.keyDetail,
                     button: "Connection…", action: { go(.connection) })
            if list.t3Steps {
                CheckRow(state: list.hubKey == true ? .ok : .missing, title: "Hub key for T3 Code",
                         detail: list.hubKey == true ? "Saved in Keychain" : list.keyOK ? "Not created · Set Up Providers creates it" : "Needs the management key first")
                CheckRow(state: list.providers == true ? .ok : .missing, title: "T3 Code providers",
                         detail: list.providers == true ? "Codex Proxy and Claude Proxy are in T3 Code" : "Not set up · use Set Up Providers below")
            }
            CheckRow(state: list.t3Connected ? .ok : .optional, title: "T3 Code connected",
                     detail: list.t3Connected ? "Threads tab is live" : "Optional", button: "T3 Code…", action: { go(.t3code) })
            switch list.recorder {
            case .recording:
                CheckRow(state: .ok, title: "Usage history", detail: "Recording", button: "History…", action: { go(.recording) })
            case .otherApp:
                CheckRow(state: .ok, title: "Usage history", detail: "Recorded by another app (Proxy Deck)", button: "History…", action: { go(.recording) })
            case .attention(let why):
                CheckRow(state: .missing, title: "Usage history", detail: why, button: "History…", action: { go(.recording) })
            case .off:
                CheckRow(state: .optional, title: "Usage history", detail: "Optional", button: "History…", action: { go(.recording) })
            }
        } header: { Text("Checklist") } footer: {
            Text("Checks update live. Hub checks use 127.0.0.1.").font(.footnote).foregroundStyle(.secondary)
        }
        ProxyClientSetupSection(monitor: monitor)
        Section {
            DisclosureGroup("Do it by hand instead") {
                step("Install the hub with Homebrew and start it as a service:")
                code("brew install cliproxyapi && brew services start cliproxyapi")
                step("The hub listens on 127.0.0.1:\(port). If its config (\(HubInstallation.detect().configPath ?? "cliproxyapi.conf")) sets another server.port, change it in Settings → CLIProxyAPI → Connection. Only loopback is supported.")
                step("Set management.secret-key in that config, restart the hub, and paste the same secret in Settings → CLIProxyAPI → Connection. It is stored in the Keychain and sent only to 127.0.0.1.")
                step("After a rejected key, nothing is sent until you enter a different one, so the hub doesn't lock this Mac out.")
            }
        } header: { Text("Manual setup") }
        Section("Optional") {
            step("T3 Code: connect it in Settings → T3 Code to see threads that need you in the panel's Threads tab.")
            step("Usage history: turn on recording in Settings → T3 Proxy → History to keep token and cost history over time.")
        }
    }
    private func step(_ s: String) -> some View { Text(s).fixedSize(horizontal: false, vertical: true) }
    private func code(_ s: String) -> some View { Text(s).monospaced().textSelection(.enabled) }
}
