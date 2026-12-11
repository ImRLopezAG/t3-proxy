import Foundation
import Network
import Testing
@testable import T3ProxyCore

/// In-process stand-in for the local hub (TCP) or the peer tunnel (Unix socket). It reads one
/// request, records it, then writes the scripted parts with their delays and closes.
private final class StubServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [Data] = [], _connections = 0, _sentAt: [Date] = []
    var requests: [Data] { lock.withLock { _requests } }
    var connections: Int { lock.withLock { _connections } }
    var lastSentAt: Date? { lock.withLock { _sentAt.last } }
    let parts: [(Data, Int)]
    let readRequest: Bool
    private var listener: NWListener!

    init(parts: [(String, Int)], readRequest: Bool = true) { self.parts = parts.map { (Data($0.0.utf8), $0.1) }; self.readRequest = readRequest }

    func start(_ endpoint: NWEndpoint) async throws -> UInt16 {
        let p = NWParameters.tcp; p.requiredLocalEndpoint = endpoint
        listener = try NWListener(using: p)
        listener.newConnectionHandler = { [self] c in
            let conn = Conn(c); conn.start()
            lock.withLock { _connections += 1 }
            Task { await self.handle(conn) }
        }
        return try await withCheckedThrowingContinuation { cont in
            let once = Once()
            listener.stateUpdateHandler = { [listener] s in
                if case .ready = s { once.run { cont.resume(returning: listener?.port?.rawValue ?? 0) } }
                if case .failed(let e) = s { once.run { cont.resume(throwing: e) } }
            }
            listener.start(queue: DispatchQueue(label: "stub"))
        }
    }
    func tcp() async throws -> UInt16 { try await start(.hostPort(host: "127.0.0.1", port: .any)) }
    func unix(_ path: String) async throws { _ = try await start(.unix(path: path)) }
    func stop() { listener?.cancel() }

    private func handle(_ conn: Conn) async {
        if readRequest {
            let r = Reader(conn)
            guard var request = await r.head(limit: 1 << 20) else { conn.cancel(); return }
            let text = String(decoding: request, as: UTF8.self).lowercased()
            if text.contains("transfer-encoding: chunked") {
                request += r.drain()
                while !request.suffix(5).elementsEqual(Data("0\r\n\r\n".utf8)) { guard let d = await conn.receive() else { break }; request += d }
            } else if let n = FrontDoor.contentLength(request), n > 0, let body = await r.bytes(n) { request += body }
            lock.withLock { _requests.append(request) }
        }
        for (data, delay) in parts {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            await conn.send(data); lock.withLock { _sentAt.append(Date()) }
        }
        conn.close()
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var items: [FrontDoorEvent] = []
    func add(_ e: FrontDoorEvent) { lock.withLock { items.append(e) } }
    var all: [FrontDoorEvent] { lock.withLock { items } }
}

private func response(_ status: Int, _ body: String, type: String = "application/json") -> String {
    "HTTP/1.1 \(status) X\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
}
private let local503 = response(503, FallbackClassifierTests.messagesUnavailable)
private let clientKey = "sk-client-FAKE-1", peerKey = "sk-peer-FAKE-2"

private func socketPath() -> String { "/tmp/t3fd-\(UUID().uuidString.prefix(8)).sock" }

private func post(_ path: String = "/v1/messages", extra: String = "", body: String = #"{"model":"m"}"#, method: String = "POST") -> Data {
    Data("\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nx-api-key: \(clientKey)\r\nAuthorization: Bearer \(clientKey)\r\nConnection: keep-alive\r\n\(extra)Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
}

/// Sends raw bytes and collects each received chunk with its arrival time until the server closes.
private func exchange(_ port: UInt16, _ request: Data) async -> (data: Data, chunks: [(Data, Date)]) {
    guard let c = await Conn.open(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), timeout: .seconds(2)) else { return (Data(), []) }
    defer { c.cancel() }
    _ = await c.send(request)
    var chunks: [(Data, Date)] = []
    while let d = await c.receive() { chunks.append((d, Date())) }
    return (chunks.reduce(Data()) { $0 + $1.0 }, chunks)
}

private struct Rig {
    let hub: StubServer, door: FrontDoor, port: UInt16, events: EventLog
    static func make(hub: StubServer, peer: @escaping @Sendable () -> FrontDoorPeer?) async throws -> Rig {
        let hubPort = try await hub.tcp(), events = EventLog()
        let door = FrontDoor(hubPort: hubPort, port: 0, peerTarget: peer, events: { events.add($0) })
        return Rig(hub: hub, door: door, port: try await door.start(), events: events)
    }
}

@Suite(.serialized) struct FrontDoorTests {
    @Test func exhaustedLocalReplaysToPeerAndStreamsItsAnswer() async throws {
        let sse = "event: message_start\ndata: {}\n\n"
        let peerHead = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        let path = socketPath(), peer = StubServer(parts: [(peerHead, 0), (sse, 0), (sse, 50)]); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        let got = await exchange(rig.port, post())
        #expect(got.data == Data((peerHead + sse + sse).utf8))
        let sent = String(decoding: try #require(peer.requests.first), as: UTF8.self)
        #expect(sent.contains("x-api-key: \(peerKey)\r\n") && sent.contains("Authorization: Bearer \(peerKey)\r\n"))
        #expect(!sent.contains(clientKey) && !sent.lowercased().contains("keep-alive") && sent.hasSuffix(#"{"model":"m"}"#))
        let toHub = String(decoding: try #require(rig.hub.requests.first), as: UTF8.self)
        #expect(toHub.contains("x-api-key: \(clientKey)") && toHub.contains("Connection: close\r\n") && !toHub.contains("keep-alive"))
        #expect(rig.events.all == [.fellBack(path: "/v1/messages")])
    }

    @Test func noPeerReturnsLocalErrorUnchanged() async throws {
        let path = socketPath(), peer = StubServer(parts: []); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { nil }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        #expect(await exchange(rig.port, post()).data == Data(local503.utf8))
        #expect(peer.connections == 0 && rig.events.all == [.peerUnreachable, .servedLocal])
    }

    @Test func missingTunnelSocketFailsFastWithLocalError() async throws {
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: socketPath(), key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop() }
        let started = Date()
        #expect(await exchange(rig.port, post()).data == Data(local503.utf8))
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func peerThatNeverAnswersFallsBackToLocalErrorAtTheDeadline() async throws {
        let path = socketPath(), peer = StubServer(parts: [("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nlate", 3000)]); try await peer.unix(path)
        let hub = StubServer(parts: [(local503, 0)]), hubPort = try await hub.tcp(), events = EventLog()
        let door = FrontDoor(hubPort: hubPort, port: 0, peerHeadTimeout: .milliseconds(300),
                             peerTarget: { FrontDoorPeer(socketPath: path, key: peerKey) }, events: { events.add($0) })
        let port = try await door.start()
        defer { door.stop(); hub.stop(); peer.stop() }
        let started = Date()
        #expect(await exchange(port, post()).data == Data(local503.utf8))
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(peer.connections == 1 && events.all == [.peerUnreachable, .servedLocal])
    }

    @Test func tunnelThatClosesWithoutBytesReturnsLocalError() async throws {
        let path = socketPath(), peer = StubServer(parts: [], readRequest: false); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        #expect(await exchange(rig.port, post()).data == Data(local503.utf8))
        #expect(peer.connections == 1 && rig.events.all == [.peerUnreachable, .servedLocal])
    }

    @Test func rejectedPeerKeyIsNeverSentAgain() async throws {
        let path = socketPath(), peer = StubServer(parts: [(response(401, #"{"error":"bad key"}"#), 0)]); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        #expect(await exchange(rig.port, post()).data == Data(local503.utf8))
        #expect(await exchange(rig.port, post()).data == Data(local503.utf8))
        #expect(peer.connections == 1)
        #expect(rig.events.all == [.peerKeyRejected, .servedLocal, .peerUnreachable, .servedLocal])
    }

    @Test func managementAndNonInferencePathsAreNeverReplayed() async throws {
        let path = socketPath(), peer = StubServer(parts: []); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        #expect(await exchange(rig.port, post("/v0/management/config", body: "", method: "GET")).data == Data(local503.utf8))
        #expect(await exchange(rig.port, post("/v0/management/api-call")).data == Data(local503.utf8))
        #expect(await exchange(rig.port, post("/v1/messages/count_tokens")).data == Data(local503.utf8))
        #expect(await exchange(rig.port, post("/v1/messages", method: "PUT")).data == Data(local503.utf8))
        #expect(peer.connections == 0 && rig.hub.connections == 4)
    }

    @Test func localStreamingIsDeliveredChunkByChunk() async throws {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        let path = socketPath(), peer = StubServer(parts: []); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(head, 0), ("data: 1\n\n", 0), ("data: 2\n\n", 400), ("data: 3\n\n", 400)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        let got = await exchange(rig.port, post())
        #expect(got.data == Data((head + "data: 1\n\ndata: 2\n\ndata: 3\n\n").utf8))
        let first = try #require(got.chunks.first { String(decoding: $0.0, as: UTF8.self).contains("data: 1") })
        let last = try #require(rig.hub.lastSentAt)
        #expect(last.timeIntervalSince(first.1) > 0.5)
        #expect(peer.connections == 0 && rig.events.all == [.servedLocal])
    }

    @Test func chunkedBodyReachesHubIntactAndOversizedBodyGets413() async throws {
        let rig = try await Rig.make(hub: StubServer(parts: [(response(200, "{}"), 0)])) { nil }
        defer { rig.door.stop(); rig.hub.stop() }
        let piece = Data(repeating: UInt8(ascii: "a"), count: 65536)
        var body = Data()
        for _ in 0..<80 { body += Data("10000\r\n".utf8) + piece + Data("\r\n".utf8) }
        body += Data("0\r\n\r\n".utf8)
        let head = Data("POST /v1/messages HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        #expect(await exchange(rig.port, head + body).data == Data(response(200, "{}").utf8))
        #expect(try #require(rig.hub.requests.first).suffix(body.count) == body)

        let huge = Data("POST /v1/messages HTTP/1.1\r\nHost: x\r\nContent-Length: \(65 << 20)\r\n\r\n".utf8)
        let got = String(decoding: await exchange(rig.port, huge).data, as: UTF8.self)
        #expect(got.hasPrefix("HTTP/1.1 413 "))
        #expect(rig.hub.connections == 1)
    }

    @Test func upgradeRequestsArePipedAndNeverReplayed() async throws {
        let path = socketPath(), peer = StubServer(parts: []); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        let request = Data("POST /v1/responses HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nContent-Length: 0\r\n\r\n".utf8)
        #expect(await exchange(rig.port, request).data == Data(local503.utf8))
        #expect(rig.hub.requests.first == request)
        #expect(peer.connections == 0)
    }

    @Test func nonLoopbackBindIsRefused() async {
        let door = FrontDoor(hubPort: 1, bindHost: "0.0.0.0", port: 0) { nil }
        await #expect(throws: FrontDoorError.nonLoopbackBind) { try await door.start() }
    }
}

extension FrontDoorTests {
    @Test func ordinaryLocalRateLimitAndOverloadAreNeverReplayed() async throws {
        let rateLimit = #"{"type":"error","error":{"type":"rate_limit_error","message":"Number of request tokens has exceeded your per-minute rate limit"}}"#
        let overloaded = #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
        for local in [response(429, rateLimit), response(503, overloaded)] {
            let path = socketPath(), peer = StubServer(parts: [(response(200, "{}"), 0)]); try await peer.unix(path)
            let rig = try await Rig.make(hub: StubServer(parts: [(local, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
            defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
            #expect(await exchange(rig.port, post()).data == Data(local.utf8))
            #expect(peer.connections == 0 && rig.events.all == [.servedLocal])
        }
    }

    @Test func concurrentReplaysNeverSendAKeyAnotherReplayGotRejected() async throws {
        let path = socketPath(), peer = StubServer(parts: [(response(401, #"{"error":"bad key"}"#), 300)]); try await peer.unix(path)
        let rig = try await Rig.make(hub: StubServer(parts: [(local503, 0)])) { FrontDoorPeer(socketPath: path, key: peerKey) }
        defer { rig.door.stop(); rig.hub.stop(); peer.stop() }
        async let a = exchange(rig.port, post()), b = exchange(rig.port, post()), c = exchange(rig.port, post())
        let all = await [a, b, c]
        #expect(all.allSatisfy { $0.data == Data(local503.utf8) })
        #expect(peer.requests.count == 1)
    }
}

@Suite struct PersistentAuthGateTests {
    @Test func rejectedDigestsSurviveARestartInAnOwnerOnlyFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("rejected-peer-keys")
        AuthGate(persistingTo: url).reject("pk-FAKE-rejected")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("pk-FAKE-rejected"))
        let mode = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)
        let restarted = AuthGate(persistingTo: url)
        #expect(!restarted.permits("pk-FAKE-rejected"))
        #expect(restarted.permits("pk-FAKE-other"))
    }
}
