import SwiftUI
import AppKit
import T3ProxyCore

/// Other Macs running T3 Proxy: lend this Mac's hub, borrow a peer's, test connections, sign in on a peer, peer login health.
struct PeersPane: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var model = PeersModel.shared
    @State private var name = ""
    @State private var host = ""
    @State private var user = NSUserName().lowercased()
    @State private var cliproxyapiPath = Peer.defaultCLIProxyAPIPath
    @State private var t3ConnectorsPath = Peer.defaultT3ConnectorsPath
    @State private var peerHubPort = String(HubPort.defaultPort)
    @State private var removing: Peer?

    var body: some View {
        Form {
            Section {
                Toggle("Let peers fall back to this Mac", isOn: Binding(get: { model.lending }, set: { on in Task { await model.setLending(on) } }))
                    .disabled(model.lendingBusy || (!model.lending && monitor.management != .connected))
                if let e = model.lendingError { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            } header: { Text("This Mac as a fallback") } footer: {
                Text("Creates a dedicated client key on this Mac's hub so a peer can use it only when all of the peer's own accounts are unavailable. Turning it off removes the key.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            ForEach(model.peers) { peer in peerSection(peer) }

            if let peer = model.healthPeer { loginsSection(peer) }

            Section {
                TextField("Name", text: $name, prompt: Text("Mac Studio"))
                TextField("Tailscale address", text: $host, prompt: Text("100.x.y.z or name.tailnet.ts.net"))
                TextField("SSH user", text: $user)
                DisclosureGroup("Advanced") {
                    TextField("cliproxyapi path", text: $cliproxyapiPath)
                    TextField("T3Connectors path", text: $t3ConnectorsPath)
                    TextField("Peer hub port", text: $peerHubPort)
                }
                if let e = model.formError { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Add Peer", action: add).disabled(name.isEmpty || host.isEmpty || user.isEmpty)
                }
            } header: { Text("Add a peer") } footer: {
                Text("Peers are reached only over SSH to their Tailscale address. SSH keys and the peer's host key must already be set up.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Peers")
        .onAppear { model.connect(monitor); model.reload() }
        .task {
            while !Task.isCancelled {
                model.refreshStatus()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog("Remove \(removing?.name ?? "peer")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { peer in
            Button("Remove Peer", role: .destructive) { model.removePeer(peer.id); removing = nil }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: { _ in Text("Fallback to this peer stops. Logins on the peer are not changed.") }
    }

    private func add() {
        if model.addPeer(name: name, host: host, user: user, cliproxyapiPath: cliproxyapiPath,
                         t3ConnectorsPath: t3ConnectorsPath, peerHubPort: peerHubPort) {
            name = ""; host = ""
        }
    }

    private func peerSection(_ peer: Peer) -> some View {
        Section {
            LabeledContent("Address") { Text("\(peer.user)@\(peer.host)").monospaced().textSelection(.enabled) }
            LabeledContent("Connection") {
                HStack(spacing: 8) {
                    if model.testing.contains(peer.id) { ProgressView().controlSize(.small) }
                    else if let r = model.testResults[peer.id] { Text(r).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                    Button("Test Connection") { Task { await model.testConnection(peer) } }.disabled(model.testing.contains(peer.id))
                }
            }
            Toggle("Borrow \(peer.name)'s proxy when my accounts are unavailable",
                   isOn: Binding(get: { peer.fallbackEnabled }, set: { on in Task { await model.setBorrow(on, for: peer) } }))
                .disabled(model.borrowing.contains(peer.id))
            if let e = model.borrowErrors[peer.id] { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            let row = model.fallbackRow(for: peer)
            LabeledContent("Fallback") {
                VStack(alignment: .trailing, spacing: 2) {
                    Label(row.title, systemImage: row.symbol)
                    if peer.fallbackEnabled, let last = model.status?.lastFallbackAt {
                        Text("Last used \(last.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Remove…", role: .destructive) { removing = peer }
            }
        } header: { Text(peer.name) }
    }

    private func loginsSection(_ peer: Peer) -> some View {
        Section {
            if let message = model.health.message {
                Label(model.health.stale ? "\(message). Showing the last report." : message, systemImage: "wifi.exclamationmark").foregroundStyle(.secondary)
            }
            let logins = model.health.result?.logins ?? []
            if logins.isEmpty {
                Text(model.checkingHealth ? "Checking \(peer.name)…" : "No logins reported by \(peer.name).").foregroundStyle(.secondary)
            } else {
                Table(logins) {
                    TableColumn("Provider", value: \.provider)
                    TableColumn("Account", value: \.label)
                    TableColumn("Health") { login in
                        Label(login.partial ? "\(login.health.title) (partial)" : login.health.title, systemImage: login.health.symbol)
                            .help(login.partial ? "\(login.health.help) \(peer.name) has no recent health check; this comes from the login file alone." : login.health.help)
                    }
                    TableColumn("Shared") { login in
                        if login.duplicate { Label("Same as this Mac", systemImage: "doc.on.doc").help("This Mac holds the same copied login. Sign in again on one of them.") }
                    }
                    TableColumn("") { login in
                        if let p = RemoteLoginProvider(name: login.provider) {
                            Button("Sign in on \(peer.name)") { model.startRemoteLogin(peer, provider: p) }.disabled(remoteBusy)
                        }
                    }
                }
                .frame(minHeight: 140)
            }
            if !(model.health.result?.duplicates ?? []).isEmpty {
                ForEach(Array(model.health.result!.duplicates.enumerated()), id: \.offset) { _, d in
                    Label("\(d.provider): \(d.localLabel) on this Mac is the same login as \(d.peerLabel) on \(peer.name).", systemImage: "exclamationmark.triangle")
                }
            }
            HStack {
                ForEach(RemoteLoginProvider.allCases, id: \.self) { p in
                    Button("Sign in to \(p.title) on \(peer.name)") { model.startRemoteLogin(peer, provider: p) }.disabled(remoteBusy)
                }
                Spacer()
                Button("Check Now") { Task { await model.refreshHealth() } }.disabled(model.checkingHealth)
            }
            if model.remoteLoginPeer == peer.id { RemoteLoginProgress(model: model, peerName: peer.name) }
        } header: { Text("Logins on \(peer.name)") } footer: {
            if let at = model.health.refreshedAt {
                Text("Checked \(at.formatted(date: .omitted, time: .shortened)). Logins are compared with salted fingerprints; no token leaves either Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var remoteBusy: Bool { model.remoteLoginPeer != nil && !model.remoteLogin.isTerminal }
}

extension RemoteLoginProvider {
    init?(name: String) {
        switch name.lowercased() {
        case "claude", "anthropic": self = .claude
        case "codex", "openai": self = .codex
        default: return nil
        }
    }
}

/// Progress for a sign-in running on a peer, matching Add Account: open page, paste-redirect fallback, cancel.
struct RemoteLoginProgress: View {
    @ObservedObject var model: PeersModel
    let peerName: String
    @State private var callback = ""
    @State private var rejected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.remoteLogin {
            case .idle: EmptyView()
            case .starting:
                HStack { ProgressView().controlSize(.small); Text("Starting sign-in on \(peerName)…") }
            case .awaitingBrowser(let url, let note):
                Text("Waiting for browser sign-in…").font(.callout).foregroundStyle(.secondary)
                if let note { Label(note.prefix(1).uppercased() + note.dropFirst() + ".", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
                Button("Open Sign-in Page", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }
                DisclosureGroup("Browser didn't return?") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Copy the full redirect address from your browser and paste it here.").font(.caption).foregroundStyle(.secondary)
                        TextField("Redirect URL", text: $callback).textFieldStyle(.roundedBorder).onSubmit(submit)
                        if rejected { Text("Paste the full localhost redirect address from this sign-in.").font(.caption).foregroundStyle(.secondary) }
                        Button("Send Callback", action: submit).disabled(callback.isEmpty)
                    }
                }
                Button("Cancel", role: .cancel) { model.cancelRemoteLogin() }
            case .succeeded(let label):
                Label("Signed in on \(peerName) (\(label))", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Done") { model.resetRemoteLogin() }
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button("Done") { model.resetRemoteLogin() }
            case .cancelled:
                Text("Sign-in cancelled.").foregroundStyle(.secondary)
                Button("Done") { model.resetRemoteLogin() }
            }
        }
    }

    private func submit() {
        rejected = !model.submitRemoteCallback(callback)
        if !rejected { callback = "" }
    }
}
