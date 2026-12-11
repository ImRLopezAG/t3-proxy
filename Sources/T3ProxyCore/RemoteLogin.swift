import Foundation

public enum RemoteLoginProvider: Sendable, CaseIterable {
    case claude, codex

    /// CLIProxyAPI fixes these callback ports, so the forward must use the same port on this Mac.
    public var callbackPort: Int { self == .claude ? 54545 : 1455 }
    var callbackPath: String { self == .claude ? "/callback" : "/auth/callback" }
    var loginFlag: String { self == .claude ? "-claude-login" : "-codex-login" }
    var oauth: OAuthProvider { self == .claude ? .claude : .codex }
    public var title: String { self == .claude ? "Claude" : "Codex" }
}

public enum RemoteLoginState: Equatable, Sendable {
    case idle, starting
    /// `note` is set when the callback forward is unavailable and the user must paste the redirect URL.
    case awaitingBrowser(url: URL, note: String?)
    case succeeded(label: String)
    case failed(String)
    case cancelled

    public var isTerminal: Bool {
        switch self { case .succeeded, .failed, .cancelled: true; default: false }
    }
}

/// One login run on a peer: `ssh -tt -L cb:127.0.0.1:cb … cliproxyapi -<provider>-login -no-browser`.
/// Raw output lines are parsed and dropped; only the resulting state is exposed.
public final class RemoteLoginSession: @unchecked Sendable {
    public static let defaultTimeout: TimeInterval = 360

    private let peer: Peer, provider: RemoteLoginProvider, runner: any PeerSSHRunning
    private let timeout: TimeInterval
    private let onChange: @Sendable (RemoteLoginState) -> Void
    private let lock = NSLock()
    private var current = RemoteLoginState.idle
    private var process: (any PeerSSHProcess)?
    private var generation = 0
    private var ctx = Context()

    private struct Context {
        var forwarding = true, retried = false
        var expectURL = false, sawURL = false, sawSuccess = false
        var savedPath: String?
        var localBindFailure = false, peerBusy = false
        var note: String?
    }

    public init(peer: Peer, provider: RemoteLoginProvider, runner: any PeerSSHRunning,
                timeout: TimeInterval = RemoteLoginSession.defaultTimeout,
                onChange: @escaping @Sendable (RemoteLoginState) -> Void = { _ in }) {
        self.peer = peer; self.provider = provider; self.runner = runner; self.timeout = timeout; self.onChange = onChange
    }

    public var state: RemoteLoginState { lock.lock(); defer { lock.unlock() }; return current }

    public func start() {
        lock.lock()
        guard current == .idle else { lock.unlock(); return }
        current = .starting; ctx = Context()
        lock.unlock()
        onChange(.starting)
        launch(forward: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.end(.failed("The sign-in took too long and was stopped. Try again."), ifLaunch: nil, afterStart: nil)
        }
    }

    public func cancel() { end(.cancelled, ifLaunch: nil, afterStart: nil) }

    /// Writes the browser's redirect URL to the peer's login. Only `http://localhost:<callback port>/…` is accepted.
    @discardableResult
    public func submitCallback(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf16.count <= 4096, !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f || $0 == " " }),
              let c = URLComponents(string: value), c.scheme?.lowercased() == "http", c.host?.lowercased() == "localhost",
              c.port == provider.callbackPort, c.path.hasPrefix("/"), c.user == nil, c.password == nil else { return false }
        lock.lock()
        guard case .awaitingBrowser = current, let process else { lock.unlock(); return false }
        lock.unlock()
        process.write(Data((value + "\n").utf8))
        return true
    }

    // MARK: process lifecycle

    private func launch(forward: Bool) {
        lock.lock()
        generation += 1; let gen = generation
        let note = ctx.note
        ctx = Context(forwarding: forward, retried: ctx.retried, note: note)
        lock.unlock()
        do {
            let argv = try PeerSSH.command(peer, remote: .cliproxyapi, arguments: [provider.loginFlag, "-no-browser"],
                                           tty: true, forward: forward ? provider.callbackPort : nil)
            let started = try runner.start(argv, line: { [weak self] stream, text in self?.handle(gen, stream, text) },
                                           exit: { [weak self] status in self?.exited(gen, status) })
            lock.lock()
            if generation == gen, !current.isTerminal { process = started; lock.unlock() } else { lock.unlock(); started.terminate() }
        } catch {
            end(.failed((error as? PeerError)?.errorDescription ?? "ssh could not be started."), ifLaunch: gen, afterStart: nil)
        }
    }

    /// Moves to a terminal state once. `ifLaunch` ignores stale callbacks from a replaced process.
    private func end(_ new: RemoteLoginState, ifLaunch: Int?, afterStart: Int?) {
        lock.lock()
        if current.isTerminal || current == .idle || (ifLaunch != nil && ifLaunch != generation) || (afterStart != nil && afterStart != generation) {
            lock.unlock(); return
        }
        current = new; generation += 1
        let victim = process; process = nil
        lock.unlock()
        victim?.terminate()
        onChange(new)
    }

    private func handle(_ gen: Int, _ stream: PeerSSHStream, _ rawLine: String) {
        let text = rawLine.replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.lock()
        guard gen == generation, !current.isTerminal else { lock.unlock(); return }
        let lower = text.lowercased()
        if ctx.expectURL {
            ctx.expectURL = false; ctx.sawURL = true
            let note = ctx.note
            lock.unlock()
            guard let url = OAuthRules.authURL(text, for: provider.oauth) else {
                end(.failed("The sign-in link was not from a trusted \(provider.title) host, so it was not opened."), ifLaunch: gen, afterStart: nil)
                return
            }
            lock.lock()
            guard gen == generation, !current.isTerminal else { lock.unlock(); return }
            current = .awaitingBrowser(url: url, note: note)
            lock.unlock()
            onChange(.awaitingBrowser(url: url, note: note))
            return
        }
        if lower.contains("visit the following url to continue authentication") { ctx.expectURL = true }
        else if lower.contains("authentication saved to ") {
            ctx.sawSuccess = true
            if let r = text.range(of: "authentication saved to ", options: .caseInsensitive) { ctx.savedPath = String(text[r.upperBound...]) }
        } else if lower.contains("authentication successful") { ctx.sawSuccess = true }
        else if stream == .stderr, Self.isLocalForwardFailure(lower) { ctx.localBindFailure = true }
        else if lower.contains("address already in use") || lower.range(of: #"\bport\b"#, options: .regularExpression) != nil { ctx.peerBusy = true }
        lock.unlock()
    }

    private static func isLocalForwardFailure(_ lower: String) -> Bool {
        lower.contains("bind [") || lower.contains("channel_setup_fwd_listener") || lower.contains("could not request local forwarding")
            || lower.contains("cannot listen to port") || lower.contains("address already in use")
    }

    private func exited(_ gen: Int, _ status: Int32) {
        lock.lock()
        guard gen == generation, !current.isTerminal else { lock.unlock(); return }
        let c = ctx
        lock.unlock()
        if status == 0, c.sawSuccess {
            end(.succeeded(label: Self.label(c.savedPath, provider)), ifLaunch: gen, afterStart: nil)
        } else if status == 0 {
            end(.failed("The login on \(peer.name) ended without saving an account."), ifLaunch: gen, afterStart: nil)
        } else if c.localBindFailure, status == 255, c.forwarding, !c.retried {
            lock.lock()
            guard gen == generation else { lock.unlock(); return }
            ctx.retried = true
            ctx.note = "callback port \(provider.callbackPort) is busy on this Mac; paste the redirect URL instead"
            process = nil
            lock.unlock()
            launch(forward: false)
        } else if c.peerBusy {
            end(.failed("A login is already running on \(peer.name); try again in a few minutes."), ifLaunch: gen, afterStart: nil)
        } else {
            end(.failed("The login on \(peer.name) did not finish (ssh exit \(status))."), ifLaunch: gen, afterStart: nil)
        }
    }

    /// File name only, with any email in it hidden.
    static func label(_ savedPath: String?, _ provider: RemoteLoginProvider) -> String {
        guard let path = savedPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return provider.title }
        return Privacy.hideEmails(URL(fileURLWithPath: path).lastPathComponent)
    }
}
