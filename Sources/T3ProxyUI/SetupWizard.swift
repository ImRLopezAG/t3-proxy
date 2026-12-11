import SwiftUI
import AppKit
import T3ProxyCore

/// Setup from scratch: install the hub, configure and start it, install the CLIs, create T3 Code's proxy providers.
/// Each step skips itself when already done. Account sign-in needs the browser, so it stays a button.
@MainActor final class SetupWizardModel: ObservableObject {
    static let shared = SetupWizardModel()

    @Published private(set) var install = HubInstallation.detect()
    @Published private(set) var hubConfigured: Bool?
    @Published private(set) var codexCLI = ClientConnectors.findExecutable(.codex) != nil
    @Published private(set) var claudeCLI = ClientConnectors.findExecutable(.claude) != nil
    @Published private(set) var busy = false
    @Published private(set) var activity: String?
    @Published private(set) var lastLine: String?
    @Published private(set) var message: String?
    @Published private(set) var failed = false
    /// The hub already has a management key this app doesn't know; replacing it needs the user's OK.
    @Published var confirmReplace = false
    private var operation: Task<Void, Never>?

    var clisInstalled: Bool { codexCLI && claudeCLI }

    func rescan() {
        install = HubInstallation.detect()
        codexCLI = ClientConnectors.findExecutable(.codex) != nil
        claudeCLI = ClientConnectors.findExecutable(.claude) != nil
        hubConfigured = install.configPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }.map(HubConfigText.managementEnabled)
    }

    func cancel() { operation?.cancel() }

    private func run(_ title: String, _ body: @escaping @MainActor () async throws -> String?) {
        guard !busy else { return }
        busy = true; failed = false; message = nil; lastLine = nil
        operation = Task { @MainActor in
            defer { busy = false; activity = nil; lastLine = nil; rescan() }
            do { message = try await body() }
            catch is CancellationError { message = "\(title) was cancelled." }
            catch { failed = true; message = (error as? LocalizedError)?.errorDescription ?? "\(title) failed." }
        }
    }

    // MARK: Steps (each returns a sentence for the UI, or nil when nothing was needed)

    private func brew() throws -> String {
        guard let brew = HubInstallation.detect().brew else { throw WizardError.noHomebrew }
        return brew
    }

    private func brewRun(_ what: String, _ args: [String]) async throws {
        activity = what
        try await HubCommand.run(try brew(), args) { line in Task { @MainActor in SetupWizardModel.shared.lastLine = line } }
    }

    func installHubStep() async throws -> String? {
        rescan()
        guard !install.installed else { return nil }
        try await brewRun("Installing CLIProxyAPI with Homebrew…", ["install", "cliproxyapi"])
        rescan()
        guard install.installed else { throw WizardError.installFailed("CLIProxyAPI") }
        return "Installed CLIProxyAPI."
    }

    /// Creates the management key and a client key when needed, limits the hub to this Mac when it takes the config
    /// over, starts or restarts the service, then hands the keys to the app. Leaves a hub this app already manages
    /// alone. Runs in the shared key queue so it never overlaps automatic key work or Create Key.
    func configureHubStep(_ monitor: Monitor, replaceExisting: Bool = false) async throws -> String? {
        try await ProxySetupStatus.shared.exclusive { try await self.configureHub(monitor, replaceExisting: replaceExisting) }
    }

    private func configureHub(_ monitor: Monitor, replaceExisting: Bool) async throws -> String? {
        rescan()
        guard let path = install.configPath else { throw WizardError.noConfig(install.prefix.map { $0 + "/etc/cliproxyapi.conf" } ?? "cliproxyapi.conf") }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        try HubConfigText.validate(text)
        // Talk to the hub on the port its config uses before any health check.
        await adoptPort(of: text, monitor)
        if monitor.management == .connected, await ProxyClient().health() { return nil } // already working
        let enabled = HubConfigText.managementEnabled(text)
        // Finish an earlier run whose new key never reached the app. The pending key is tried on its own client
        // first, so a stale one (the config was changed since) never replaces the app's saved key.
        if enabled, let pending = await Task.detached(operation: { PendingManagementKey.load() }).value {
            try await startHubIfNeeded()
            switch await Self.hubAccepts(pending) {
            case true:
                guard await monitor.setKey(pending) == .saved else { throw WizardError.keychain }
                PendingManagementKey.remove()
                await monitor.refresh()
                return "Finished configuring CLIProxyAPI."
            case false: PendingManagementKey.remove() // stale: the hub uses another key now
            case nil: throw WizardError.hubDidNotStart
            }
        }
        // The app already holds a key for a configured hub: never replace it, only make sure the hub runs.
        if enabled && monitor.hasKey && monitor.management != .rejected {
            guard try await startHubIfNeeded() else { await monitor.refresh(); return nil }
            await monitor.refresh()
            return "Started CLIProxyAPI."
        }
        if enabled && !replaceExisting {
            confirmReplace = true
            throw WizardError.existingKey
        }
        activity = "Configuring CLIProxyAPI…"
        let secret = try ClientKeyGenerator.generate()
        let saved = await Task.detached { HubInferenceKey.load() }.value
        let clientKey = try saved ?? ClientKeyGenerator.generate()
        let needsClient = !HubConfigText.clientKeys(text).contains(clientKey)
        let edit = HubConfigEdit(managementSecret: secret, clientKey: needsClient ? clientKey : nil, loopbackOnly: true)
        let updated = try HubConfigText.apply(edit, to: text)
        // Both keys are in the Keychain before the config changes, so a failed start or a cancel can be finished
        // by running setup again. The management key reaches the app only once the hub runs with it.
        do {
            try PendingManagementKey.save(secret)
            if saved == nil { try HubInferenceKey.save(clientKey) }
        } catch { throw WizardError.keychainBeforeChange }
        try Task.checkCancellation() // last point where a cancel leaves the hub untouched
        _ = try HubConfigText.write(updated, to: path)
        await adoptPort(of: updated, monitor)
        let running = await ProxyClient().health()
        try await brewRun(running ? "Restarting CLIProxyAPI…" : "Starting CLIProxyAPI…", ["services", running ? "restart" : "start", "cliproxyapi"])
        try await waitForHub()
        guard await monitor.setKey(secret) == .saved else { throw WizardError.keychain }
        PendingManagementKey.remove()
        await monitor.refresh()
        return "CLIProxyAPI is configured, running on 127.0.0.1:\(HubPort.current()) and only reachable from this Mac."
    }

    /// Whether the hub accepts `key` as its management key, asked on a separate client so a wrong key never touches
    /// the app's saved key or its rejected-key lock. nil when the hub couldn't be asked.
    static func hubAccepts(_ key: String) async -> Bool? {
        do { _ = try await ManagementClient(endpoint: .configured()).routingConfig(key: key); return true }
        catch ProxyError.unauthorized { return false }
        catch { return nil }
    }

    /// Follows the config's `server.port` so the app and the launchers talk to the hub.
    private func adoptPort(of text: String, _ monitor: Monitor) async {
        guard let port = HubConfigText.port(text), HubPort.isValid(port), port != HubPort.current() else { return }
        _ = HubPort.save(port); PeersModel.shared.hubPortChanged(port); await monitor.setEndpoint(ProxyEndpoint(port: port))
    }

    /// Starts the service when the hub doesn't answer. Returns whether it had to start it.
    @discardableResult
    private func startHubIfNeeded() async throws -> Bool {
        guard !(await ProxyClient().health()) else { return false }
        try await brewRun("Starting CLIProxyAPI…", ["services", "start", "cliproxyapi"])
        try await waitForHub()
        return true
    }

    private func waitForHub() async throws {
        activity = "Waiting for CLIProxyAPI…"
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(500))
            if await ProxyClient().health() { return }
        }
        throw WizardError.hubDidNotStart
    }

    func installCLIsStep() async throws -> String? {
        rescan()
        var done: [String] = []
        if !codexCLI { try await brewRun("Installing Codex CLI with Homebrew…", ["install", "codex"]); done.append("Codex CLI") }
        if !claudeCLI { try await brewRun("Installing Claude Code with Homebrew…", ["install", "--cask", "claude-code"]); done.append("Claude Code") }
        rescan()
        guard clisInstalled else { throw WizardError.installFailed(codexCLI ? "Claude Code" : "Codex CLI") }
        return done.isEmpty ? nil : "Installed " + done.joined(separator: " and ") + "."
    }

    func providersStep(_ monitor: Monitor) async throws -> String? {
        await ProxySetupStatus.shared.refresh()
        if ProxySetupStatus.shared.providers == true, ProxySetupStatus.shared.hasHubKey == true {
            return await ProxySetupStatus.shared.ensureKey(monitor, force: true)
        }
        activity = "Creating Codex Proxy and Claude Proxy…"
        return try await installProxyProviders(monitor: monitor)
    }

    // MARK: Buttons

    func installHub() { run("Installing CLIProxyAPI") { try await self.installHubStep() ?? "CLIProxyAPI is already installed." } }
    func configureHub(_ m: Monitor, replace: Bool = false) {
        run("Configuring CLIProxyAPI") { try await self.configureHubStep(m, replaceExisting: replace) ?? "CLIProxyAPI is already configured." }
    }
    func installCLIs() { run("Installing the CLIs") { try await self.installCLIsStep() ?? "Codex CLI and Claude Code are already installed." } }
    func setUpProviders(_ m: Monitor) { run("Provider setup") { try await self.providersStep(m) ?? "Codex Proxy and Claude Proxy are ready." } }

    func setUpEverything(_ m: Monitor, replace: Bool = false) {
        run("Setup") {
            var notes: [String] = []
            if let n = try await self.installHubStep() { notes.append(n) }
            if let n = try await self.configureHubStep(m, replaceExisting: replace) { notes.append(n) }
            if let n = try await self.installCLIsStep() { notes.append(n) }
            if let n = try await self.providersStep(m) { notes.append(n) }
            let next = m.accounts.isEmpty ? " Next: sign in a Claude or Codex account." : ""
            return (notes.isEmpty ? "Everything is already set up." : notes.joined(separator: " ")) + next
        }
    }
}

enum WizardError: Error, LocalizedError {
    case noHomebrew, installFailed(String), noConfig(String), existingKey, hubDidNotStart, keychain, keychainBeforeChange
    var errorDescription: String? {
        switch self {
        case .noHomebrew: "Homebrew is needed to install CLIProxyAPI. Install it from brew.sh, then run setup again."
        case .installFailed(let what): "\(what) didn't install. Check Homebrew's output and try again."
        case .noConfig(let path): "CLIProxyAPI's config wasn't found at \(path). Reinstall it with Homebrew, then run setup again."
        case .existingKey: "CLIProxyAPI already has a management key that T3 Proxy doesn't know. Paste it in CLIProxyAPI → Connection, or replace it."
        case .hubDidNotStart: "CLIProxyAPI didn't start. Its new keys are saved, so Configure finishes the job once it runs. The old config is backed up next to it (cliproxyapi.conf.t3-backup-…)."
        case .keychain: "The hub is configured, but the app couldn't take its management key. Run Configure again to finish."
        case .keychainBeforeChange: "The new keys couldn't be saved in the Keychain, so the hub's config wasn't changed."
        }
    }
}

/// The from-scratch steps, shown first on Settings → T3 Proxy → Setup.
struct SetupWizardSection: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var model = SetupWizardModel.shared
    @ObservedObject private var status = ProxySetupStatus.shared

    var body: some View {
        let hubOK = monitor.reachability == .live && monitor.management == .connected
        Section {
            step(model.install.installed, "1 · Install CLIProxyAPI",
                 model.install.installed ? "Installed with Homebrew" : model.install.brew == nil ? "Needs Homebrew (brew.sh)" : "Not installed",
                 "Install", disabled: model.install.brew == nil) { model.installHub() }
            step(hubOK, "2 · Configure and start the hub",
                 hubOK ? "Running on \(monitor.endpointLabel) with a management key" : "Creates the management key, limits the hub to this Mac and starts it",
                 "Configure", disabled: !model.install.installed) { model.configureHub(monitor) }
            step(model.clisInstalled, "3 · Codex CLI and Claude Code",
                 model.clisInstalled ? "Installed" : [model.codexCLI ? nil : "Codex CLI", model.claudeCLI ? nil : "Claude Code"].compactMap { $0 }.joined(separator: " and ") + " missing",
                 "Install", disabled: model.install.brew == nil) { model.installCLIs() }
            step(status.providers == true && status.hasHubKey == true, "4 · T3 Code providers",
                 status.providers == true ? (status.hasHubKey == true ? "Codex Proxy and Claude Proxy, with a hub key" : "Set up · hub key missing")
                                          : "Creates the Codex Proxy and Claude Proxy folders and adds them to T3 Code",
                 "Set Up", disabled: !hubOK || !model.clisInstalled) { model.setUpProviders(monitor) }
            step(!monitor.accounts.isEmpty, "5 · Sign in an account",
                 monitor.accounts.isEmpty ? "Sign in a Claude or Codex subscription in the browser" : "\(monitor.accounts.count) signed in",
                 "Add Account…", disabled: !hubOK) { SettingsRouter.shared.pane = .addAccount }
            HStack {
                Button("Set Up Everything") { model.setUpEverything(monitor) }
                    .buttonStyle(.borderedProminent).disabled(model.busy).keyboardShortcut(.defaultAction)
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text(model.activity ?? "Working…").font(.caption)
                    Spacer()
                    Button("Cancel") { model.cancel() }
                } else { Spacer() }
            }
            if model.busy, let line = model.lastLine {
                Text(line).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let message = model.message {
                Text(message).foregroundStyle(model.failed ? .orange : .primary).textSelection(.enabled)
            }
        } header: { Text("Set up from scratch") } footer: {
            Text("Uses Homebrew. The hub's config is backed up before it's changed, and keys go only to the Keychain and the hub's config — they're never shown.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .task { model.rescan(); await status.refresh() }
        .alert("Replace CLIProxyAPI's management key?", isPresented: $model.confirmReplace) {
            Button("Replace Key", role: .destructive) { model.setUpEverything(monitor, replace: true) }
            Button("Enter Existing Key…") { SettingsRouter.shared.pane = .connection }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The hub already has a management key. Replacing it signs out other apps that use the old key. You can paste the existing key instead.")
        }
    }

    private func step(_ done: Bool, _ title: String, _ detail: String, _ button: String, disabled: Bool,
                      action: @escaping () -> Void) -> some View {
        LabeledContent {
            if !done { Button(button, action: action).disabled(disabled || model.busy).fixedSize() }
            else { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}
