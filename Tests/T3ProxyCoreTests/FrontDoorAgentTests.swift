import Foundation
import Network
import Testing
@testable import T3ProxyCore

private final class Calls: @unchecked Sendable {
    private let lock = NSLock(); private var _all: [[String]] = []
    var all: [[String]] { lock.withLock { _all } }
    func record(_ a: [String]) -> Int32 { lock.withLock { _all.append(a) }; return 0 }
}

private struct ScriptedRunner: PeerSSHRunning {
    let result: PeerSSHResult
    func run(_ arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> PeerSSHResult {
        #expect(arguments.last?.hasSuffix("T3Connectors' peer-key") == true)
        return result
    }
    func start(_ arguments: [String], line: @escaping @Sendable (PeerSSHStream, String) -> Void, exit: @escaping @Sendable (Int32) -> Void) throws -> any PeerSSHProcess { throw PeerError.launch }
}

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3fd-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
private func mode(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1 }

@Suite struct FrontDoorAgentTests {
    let peer = try! Peer(name: "Studio", host: "100.100.1.2", user: "angel", fallbackEnabled: true)

    @Test func plistKeepsTheAgentAliveRunningFrontDoor() throws {
        let plist = try PropertyListSerialization.propertyList(from: FrontDoorAgent.plist(executable: "/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors"), format: nil) as? [String: Any]
        #expect(plist?["Label"] as? String == "dev.t3proxy.front-door")
        #expect(plist?["KeepAlive"] as? Bool == true)
        #expect(plist?["ProgramArguments"] as? [String] == ["/Applications/T3 Proxy.app/Contents/MacOS/T3Connectors", "front-door"])
    }

    @Test func installAndRemoveIssueTheExpectedLaunchctlCalls() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Calls()
        #expect(try FrontDoorAgent.install(executable: "/x/T3Connectors", launchAgents: dir, uid: 501, runner: { calls.record($0) }))
        let plist = dir.appendingPathComponent("dev.t3proxy.front-door.plist")
        #expect(FileManager.default.fileExists(atPath: plist.path))
        #expect(calls.all == [["bootout", "gui/501/dev.t3proxy.front-door"], ["bootstrap", "gui/501", plist.path]])
        FrontDoorAgent.remove(launchAgents: dir, uid: 501, runner: { calls.record($0) })
        #expect(calls.all.last == ["bootout", "gui/501/dev.t3proxy.front-door"])
        #expect(!FileManager.default.fileExists(atPath: plist.path))
    }

    @Test func configAndStatusFilesAre0600WithoutKeyMaterial() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let config = FrontDoorConfig(hubPort: 8317, peer: peer, keyUpdatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try FrontDoorAgent.writeConfig(config, in: dir)
        let status = FrontDoorStatus(tunnel: .reachable, reachable: true, keyGated: false, lastFallbackAt: Date(timeIntervalSince1970: 1_700_000_100))
        try FrontDoorAgent.writeStatus(status, in: dir)
        #expect(FrontDoorAgent.readConfig(in: dir) == config)
        #expect(FrontDoorAgent.readStatus(in: dir)?.tunnel == .reachable)
        for url in [FrontDoorAgent.configURL(in: dir), FrontDoorAgent.statusURL(in: dir)] {
            #expect(mode(url) == 0o600)
            let text = try String(contentsOf: url, encoding: .utf8).lowercased()
            #expect(!text.contains("key\":\"") && !text.contains("pk-fake") && !text.contains("token"))
        }
        let socket = try FrontDoorAgent.socketPath(in: dir)
        #expect(mode(URL(fileURLWithPath: socket).deletingLastPathComponent()) == 0o700)
    }

    @Test func launcherPicksTheFrontDoorOnlyWhenListening() {
        #expect(LaunchRouting.port(frontDoorListening: true, hubPort: 8317) == 8319)
        #expect(LaunchRouting.port(frontDoorListening: false, hubPort: 8317) == 8317)
        let user = ["-p", "hello"]
        // With the agent not listening, the launch points at the hub and argv is exactly the user's.
        #expect(LaunchRouting.argv(kind: "claude", binary: "/c", userArguments: user, frontDoorListening: false, hubPort: 8317) == ["/c", "-p", "hello"])
        #expect(LaunchRouting.argv(kind: "codex", binary: "/x", userArguments: user, frontDoorListening: false, hubPort: 8317) == ["/x", "-p", "hello"])
        // With the front door, only the single base-URL override is added, ahead of the user's arguments.
        #expect(LaunchRouting.argv(kind: "claude", binary: "/c", userArguments: user, frontDoorListening: true, hubPort: 8317)
                == ["/c", "--settings", #"{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:8319"}}"#, "-p", "hello"])
        #expect(LaunchRouting.argv(kind: "codex", binary: "/x", userArguments: user, frontDoorListening: true, hubPort: 8317)
                == ["/x", "-c", #"model_providers.cliproxy.base_url="http://127.0.0.1:8319/v1""#, "-p", "hello"])
    }

    @Test func listeningProbeSeesOpenAndClosedPorts() async throws {
        let p = NWParameters.tcp; p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: p)
        l.newConnectionHandler = { $0.cancel() }
        let port: UInt16 = await withCheckedContinuation { c in
            let once = Once()
            l.stateUpdateHandler = { s in if case .ready = s { once.run { c.resume(returning: l.port!.rawValue) } } }
            l.start(queue: .global())
        }
        #expect(LaunchRouting.isListening(port: port))
        l.cancel(); try await Task.sleep(for: .milliseconds(100))
        let start = Date()
        #expect(!LaunchRouting.isListening(port: port))
        #expect(Date().timeIntervalSince(start) < 0.5)
    }

    @Test func peerKeyPullSavesTheKeyAndNeverLeaksIt() async throws {
        #expect(try await PeerKeyPull.run(peer, runner: ScriptedRunner(result: .init(status: 0, stdout: Data("pk-FAKE-abc_123\n".utf8)))) == "pk-FAKE-abc_123")

        await #expect(throws: PeerKeyPullError.fallbackOff(peer: "Studio")) {
            _ = try await PeerKeyPull.run(peer, runner: ScriptedRunner(result: .init(status: 3)))
        }
        #expect(PeerKeyPullError.fallbackOff(peer: "Studio").localizedDescription == "Turn on 'Let peers fall back to this Mac' on Studio.")
        for result in [PeerSSHResult(status: 1, stdout: Data("pk-FAKE-secret\n".utf8), stderr: Data("pk-FAKE-secret".utf8)),
                       PeerSSHResult(status: 0, stdout: Data("pk-FAKE-secret\nextra words\n".utf8))] {
            do { _ = try await PeerKeyPull.run(peer, runner: ScriptedRunner(result: result)); Issue.record("expected failure") }
            catch { #expect(!"\(error) \(error.localizedDescription)".contains("pk-FAKE-secret")) }
        }
    }
}

/// Opt-in end-to-end check (T3_PEER_E2E=1): two throwaway CLIProxyAPI hubs on spare loopback ports with temp
/// auth dirs, each with a fake API-key upstream served by an in-process stub. The local upstream always answers
/// 429, so the local hub reports every credential cooling down, and the front door falls back through a
/// Unix-socket stand-in for the SSH tunnel to the other hub, using the peer key. Never touches 8317 or real config.
@Suite struct PeerFallbackLiveTests {
    /// Answers every request with one fixed response.
    private func upstream(_ response: String) async throws -> (NWListener, UInt16) {
        let p = NWParameters.tcp; p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: p)
        l.newConnectionHandler = { c in
            let conn = Conn(c); conn.start()
            Task { _ = await Reader(conn).head(limit: 65536); await conn.send(Data(response.utf8)); conn.close() }
        }
        let port: UInt16 = await withCheckedContinuation { c in
            let once = Once()
            l.stateUpdateHandler = { s in if case .ready = s { once.run { c.resume(returning: l.port!.rawValue) } } }
            l.start(queue: .global())
        }
        return (l, port)
    }

    private func hub(port: Int, clientKey: String, upstream: UInt16, in dir: URL, template: String) throws -> Process {
        let secret = try ClientKeyGenerator.generate()
        var text = try HubConfigText.apply(.init(managementSecret: secret, clientKey: clientKey, loopbackOnly: true), to: template)
        text = text.replacingOccurrences(of: "\n  port: 8317\n", with: "\n  port: \(port)\n")
            .replacingOccurrences(of: "auth-dir: \"~/.cli-proxy-api\"", with: "auth-dir: \"\(dir.path)/auth-\(port)\"")
        guard text.contains("port: \(port)") else { throw PeerError.invalidPort }
        text += """

        api-keys:
          claude:
            - name: stub
              base-url: "http://127.0.0.1:\(upstream)"
              keys:
                - api-key: "sk-FAKE-upstream-0001"
              models:
                - name: "stub-model"
                  alias: "stub-model"

        """
        let conf = dir.appendingPathComponent("hub-\(port).conf").path
        try text.write(toFile: conf, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/cliproxyapi")
        p.arguments = ["-config", conf]; p.currentDirectoryURL = dir
        p.standardOutput = FileHandle(forWritingAtPath: "/dev/null"); p.standardError = p.standardOutput
        try p.run()
        return p
    }

    @Test func frontDoorFallsBackThroughTheSocketToThePeerHub() async throws {
        guard ProcessInfo.processInfo.environment["T3_PEER_E2E"] == "1",
              let template = try? String(contentsOfFile: "/opt/homebrew/etc/cliproxyapi.conf.default", encoding: .utf8) else { return }
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("t3pf-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let localPort = 18427, peerPort = 18437
        let clientKey = try ClientKeyGenerator.generate(), peerKey = try ClientKeyGenerator.generate()
        let limited = #"{"type":"error","error":{"type":"rate_limit_error","message":"rate limited"}}"#
        let (localUp, localUpPort) = try await upstream("HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\nRetry-After: 600\r\nContent-Length: \(limited.utf8.count)\r\nConnection: close\r\n\r\n\(limited)")
        defer { localUp.cancel() }
        let answer = #"{"id":"msg_peer","type":"message","role":"assistant","model":"stub-model","content":[{"type":"text","text":"from-peer"}],"stop_reason":"end_turn","usage":{"input_tokens":1,"output_tokens":1}}"#
        let (peerUp, peerUpPort) = try await upstream("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(answer.utf8.count)\r\nConnection: close\r\n\r\n\(answer)")
        defer { peerUp.cancel() }
        let local = try hub(port: localPort, clientKey: clientKey, upstream: localUpPort, in: dir, template: template)
        defer { local.terminate(); local.waitUntilExit() }
        let remote = try hub(port: peerPort, clientKey: peerKey, upstream: peerUpPort, in: dir, template: template)
        defer { remote.terminate(); remote.waitUntilExit() }

        // Stand-in for `ssh -L <socket>:127.0.0.1:<peerPort>`.
        let socketPath = dir.appendingPathComponent("peer.sock").path
        let sp = NWParameters.tcp; sp.requiredLocalEndpoint = .unix(path: socketPath)
        let relay = try NWListener(using: sp)
        relay.newConnectionHandler = { c in
            let inbound = Conn(c); inbound.start()
            Task {
                guard let out = await Conn.open(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(peerPort))!), timeout: .seconds(2)) else { inbound.cancel(); return }
                await withTaskGroup(of: Void.self) { g in
                    g.addTask { await FrontDoor.pump(inbound, out) }
                    g.addTask { await FrontDoor.pump(out, inbound) }
                    await g.next(); try? await Task.sleep(for: .milliseconds(500)); out.cancel(); inbound.cancel()
                }
            }
        }
        relay.start(queue: .global())
        defer { relay.cancel() }

        func get(_ port: Int, _ path: String, key: String) async -> Int {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!); r.timeoutInterval = 2
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            return ((try? await URLSession.shared.data(for: r))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        }
        var up = false
        for _ in 0..<40 {
            if await get(localPort, "/v1/models", key: clientKey) == 200, await get(peerPort, "/v1/models", key: peerKey) == 200 { up = true; break }
            try await Task.sleep(for: .milliseconds(250))
        }
        #expect(up)

        // The real probe through the socket stand-in, with the peer key.
        #expect(await PeerTunnel.httpProbe(socketPath, peerKey) == 200)
        #expect(await PeerTunnel.httpProbe(socketPath, "wrong-FAKE") == 401)

        let events = EventLog()
        let door = FrontDoor(hubPort: UInt16(localPort), port: 0, peerTarget: { FrontDoorPeer(socketPath: socketPath, key: peerKey) }, events: { events.add($0) })
        let port = try await door.start()
        defer { door.stop() }
        func post() async throws -> (Int, String) {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!); r.httpMethod = "POST"; r.timeoutInterval = 20
            r.setValue("Bearer \(clientKey)", forHTTPHeaderField: "Authorization"); r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = Data(#"{"model":"stub-model","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}"#.utf8)
            let (body, response) = try await URLSession.shared.data(for: r)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: body, as: UTF8.self))
        }
        // The first request may surface the upstream 429 itself; once the key is cooling down the hub says so.
        var result = try await post()
        if !events.all.contains(.fellBack(path: "/v1/messages")) { result = try await post() }
        #expect(events.all.contains(.fellBack(path: "/v1/messages")))
        #expect(result.0 == 200)
        #expect(result.1.contains("from-peer"))
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var events: [FrontDoorEvent] = []
    var all: [FrontDoorEvent] { lock.withLock { events } }
    func add(_ e: FrontDoorEvent) { lock.withLock { events.append(e) } }
}
