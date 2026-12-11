import Foundation
import Darwin
import Network
import T3ProxyCore

@main struct ConnectorMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        if args.count >= 6, args[1] == "launch" {
            launch(Array(args.dropFirst(2)))
            return
        }
        if args.count == 2, args[1] == "front-door" {
            await FrontDoorHost().run()
        }
        if args.count == 2, PeerCommand.commands.contains(args[1]) {
            // Only peer-report reads stdin (a 64-hex salt); cap it so a stray stream can't grow without bound.
            var input = Data()
            if args[1] == "peer-report" {
                var buffer = [UInt8](repeating: 0, count: 256)
                while input.count <= 128 {
                    let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                    if count <= 0 { break }
                    input.append(contentsOf: buffer.prefix(count))
                }
            }
            let result = PeerCommand.run(args[1], stdin: input, authDir: AuthDirScanner.installedAuthDirectory(), supportDir: HealthSnapshot.defaultDirectory)
            FileHandle.standardOutput.write(result.output)
            exit(result.status)
        }
        guard args.count == 3, args[1] == "connect", let id = UUID(uuidString: args[2]) else {
            FileHandle.standardError.write(Data("Usage: T3Connectors connect <connection-id>\n".utf8)); exit(2)
        }
        let relay: ManagedMCPRelay
        do { relay = try ManagedMCPRelay(id: id) }
        catch { FileHandle.standardError.write(Data("The managed MCP connection is unavailable. Check it in T3 Proxy.\n".utf8)); exit(1) }
        let session = ManagedMCPSession(relay)
        defer { session.finish() }
        var pending = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count <= 0 { break }
            pending.append(contentsOf: buffer.prefix(count))
            guard pending.count <= 1024 * 1024 else { exit(2) }
            while let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline]); pending.removeSubrange(...newline)
                session.submit(line) { FileHandle.standardOutput.write($0 + Data([10])) }
            }
        }
    }
    static func launch(_ args: [String]) {
        guard args.count >= 4, ["codex", "claude"].contains(args[0]), args[1].hasPrefix("/"), args[2].hasPrefix("/"), let port = Int(args[3]), HubPort.isValid(port) else { exit(2) }
        let kind = args[0], home = args[1], binary = args[2]
        let keyName = ManagedLauncher.keyVariable(kind: kind)
        // The launcher normally exports the key; the Keychain is read only for launchers written before it did.
        guard let key = ManagedLauncher.clientKey(ambient: ProcessInfo.processInfo.environment[keyName], keychain: {
            (try? ConnectorCredentialStore(account: HubInferenceKey.account).load())?.accessToken
        }) else {
            FileHandle.standardError.write(Data("Create a hub key in T3 Proxy → Settings → T3 Code → Proxy client setup.\n".utf8)); exit(1)
        }
        setenv(keyName, key, 1)
        setenv(kind == "codex" ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR", home, 1)
        // The front door when it is listening; otherwise straight to the hub, so clients work without T3 Proxy.
        let listening = LaunchRouting.isListening()
        let target = LaunchRouting.port(frontDoorListening: listening, hubPort: port)
        if kind == "claude" { setenv("ANTHROPIC_BASE_URL", "http://127.0.0.1:\(target)", 1) }
        let argv = LaunchRouting.argv(kind: kind, binary: binary, userArguments: Array(args.dropFirst(4)), frontDoorListening: listening, hubPort: port)
            .map { strdup($0) } + [nil]
        argv.withUnsafeBufferPointer { _ = execv(binary, $0.baseAddress!) }
        for pointer in argv { if let pointer { free(pointer) } }
        FileHandle.standardError.write(Data("The configured client executable could not be started.\n".utf8)); exit(1)
    }
}

/// `T3Connectors front-door`: the loopback front door plus the peer tunnel, run by the LaunchAgent.
/// Re-reads `front-door.json` when it changes and writes `front-door-status.json` on every change.
final class FrontDoorHost: @unchecked Sendable {
    private let dir = HealthSnapshot.defaultDirectory
    private let lock = NSLock()
    private var lastFallbackAt: Date?
    private var tunnel: PeerTunnel?

    func run() async -> Never {
        var config = FrontDoorAgent.readConfig(in: dir) ?? FrontDoorConfig()
        var stamp = modified()
        guard let socket = try? FrontDoorAgent.socketPath(in: dir) else { exit(1) }
        let tunnel = PeerTunnel(socketPath: socket, gate: AuthGate(persistingTo: FrontDoorAgent.rejectedKeysURL(in: dir)), onChange: { [weak self] in self?.writeStatus() })
        lock.withLock { self.tunnel = tunnel }
        let door = FrontDoor(hubPort: UInt16(clamping: config.hubPort), gate: tunnel.gate, peerTarget: { tunnel.peerTarget() }, events: { [weak self] event in
            guard let self else { return }
            switch event {
            case .fellBack: lock.withLock { lastFallbackAt = Date() }; writeStatus()
            case .peerKeyRejected: writeStatus()
            case .servedLocal, .peerUnreachable: break
            }
        })
        // A failed bind exits; launchd's KeepAlive starts the agent again.
        guard (try? await door.start()) != nil else { exit(1) }
        apply(config, to: tunnel)
        let monitor = NWPathMonitor()
        // A network change retries a down tunnel at once instead of waiting out its backoff.
        monitor.pathUpdateHandler = { _ in tunnel.networkChanged() }
        monitor.start(queue: DispatchQueue(label: "dev.t3proxy.front-door.path"))
        writeStatus()
        while true {
            try? await Task.sleep(for: .seconds(1))
            let now = modified()
            if now != stamp {
                stamp = now
                let next = FrontDoorAgent.readConfig(in: dir) ?? FrontDoorConfig()
                // The listener's hub port is fixed for its lifetime; launchd restarts the agent with the new one.
                if next.hubPort != config.hubPort { exit(0) }
                config = next; apply(config, to: tunnel)
            }
            await tunnel.tick()
        }
    }

    private func apply(_ config: FrontDoorConfig, to tunnel: PeerTunnel) {
        guard let peer = config.peer, peer.fallbackEnabled else { tunnel.configure(peer: nil, key: nil); return }
        let key = (try? ConnectorCredentialStore(account: FrontDoorAgent.keyAccount(peer.id)).load())?.accessToken
        tunnel.configure(peer: peer, key: key.flatMap { $0.isEmpty ? nil : $0 })
    }

    private func modified() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: FrontDoorAgent.configURL(in: dir).path))?[.modificationDate] as? Date
    }

    private func writeStatus() {
        guard let tunnel = lock.withLock({ tunnel }) else { return }
        let state = tunnel.state
        let status = FrontDoorStatus(tunnel: state, reachable: state == .reachable, keyGated: tunnel.keyGated, lastFallbackAt: lock.withLock { lastFallbackAt })
        try? FrontDoorAgent.writeStatus(status, in: dir)
    }
}
