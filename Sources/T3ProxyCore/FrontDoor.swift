import Foundation
import Network

/// Where a fallback replay goes: the peer tunnel's Unix socket and the peer access key it accepts.
public struct FrontDoorPeer: Sendable, Equatable {
    public var socketPath: String, key: String
    public init(socketPath: String, key: String) { self.socketPath = socketPath; self.key = key }
}

/// Redacted per-request decisions for the status file. Never carries headers, bodies or keys.
public enum FrontDoorEvent: Sendable, Equatable { case servedLocal, fellBack(path: String), peerUnreachable, peerKeyRejected }

public enum FrontDoorError: Error, Equatable { case nonLoopbackBind, listenerFailed }

/// Loopback pass-through in front of the local hub. Every request goes to the hub first; only a
/// POST to an inference path whose local answer says no local credential can serve it is replayed
/// to the peer tunnel, with the client's key swapped for the peer access key. Any peer failure
/// before a response head arrives returns the original local response. Bytes are piped, not
/// re-framed, so streaming responses reach the client as they are sent.
public final class FrontDoor: @unchecked Sendable {
    public static let port: UInt16 = 8319
    public static let bodyLimit = 64 << 20
    static let headLimit = 65536
    static let inferencePaths: Set<String> = ["/v1/messages", "/v1/chat/completions", "/v1/responses", "/v1/completions"]
    static let hopByHop: Set<String> = ["connection", "keep-alive", "proxy-connection", "proxy-authenticate", "proxy-authorization", "te", "trailer", "upgrade"]

    private let hub: NWEndpoint, bindHost: String, bindPort: UInt16
    private let peerTarget: @Sendable () -> FrontDoorPeer?
    /// How long a replayed request may wait for the peer's response head. Claude and OpenAI streams
    /// send their first event right away, so a healthy peer answers well inside this; a hung one
    /// gets the original local error instead of holding the client.
    private let peerHeadTimeout: Duration
    /// After a peer 401/403 that key is never sent again until a different key is supplied,
    /// so a wrong key cannot earn a ban on the peer's own loopback.
    public let gate: AuthGate
    private let events: @Sendable (FrontDoorEvent) -> Void
    private let lock = NSLock()
    private var listener: NWListener?

    public init(hubHost: String = "127.0.0.1", hubPort: UInt16, bindHost: String = "127.0.0.1", port: UInt16 = FrontDoor.port, gate: AuthGate = AuthGate(), peerHeadTimeout: Duration = .seconds(60),
                peerTarget: @escaping @Sendable () -> FrontDoorPeer?, events: @escaping @Sendable (FrontDoorEvent) -> Void = { _ in }) {
        hub = .hostPort(host: NWEndpoint.Host(hubHost), port: NWEndpoint.Port(rawValue: hubPort) ?? .any)
        self.bindHost = bindHost; bindPort = port; self.gate = gate; self.peerHeadTimeout = peerHeadTimeout; self.peerTarget = peerTarget; self.events = events
    }

    /// Binds 127.0.0.1 only and returns the bound port (useful when the port is 0).
    public func start() async throws -> UInt16 {
        guard bindHost == "127.0.0.1" else { throw FrontDoorError.nonLoopbackBind }
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: bindPort) ?? .any)
        p.allowLocalEndpointReuse = false
        let l = try NWListener(using: p)
        l.newConnectionHandler = { [weak self] c in
            guard let self else { c.cancel(); return }
            let client = Conn(c); client.start()
            Task { await self.serve(client) }
        }
        lock.withLock { listener = l }
        return try await withCheckedThrowingContinuation { cont in
            let once = Once()
            l.stateUpdateHandler = { [weak l] state in
                switch state {
                case .ready: once.run { cont.resume(returning: l?.port?.rawValue ?? 0) }
                case .failed, .cancelled: l?.cancel(); once.run { cont.resume(throwing: FrontDoorError.listenerFailed) }
                default: break
                }
            }
            l.start(queue: DispatchQueue(label: "dev.t3-proxy.front-door"))
        }
    }

    public func stop() { lock.withLock { listener?.cancel(); listener = nil } }

    // MARK: - One request per connection

    func serve(_ client: Conn) async {
        defer { client.close() }
        let reader = Reader(client)
        guard let headData = await reader.head(limit: Self.headLimit) else {
            if reader.overflow { await client.send(Self.error(431, "Request headers are too large.")) }; return
        }
        guard let head = RequestHead(headData) else { await client.send(Self.error(400, "Invalid request.")); return }
        if head.value("upgrade") != nil { await pipeUpgrade(client, reader, head: headData); return }

        let body: Data
        switch await readBody(reader, head) {
        case .ok(let b): body = b
        case .tooLarge: await client.send(Self.error(413, "Request body is too large.")); return
        case .invalid: await client.send(Self.error(400, "Invalid request body.")); return
        }

        guard let local = await Conn.open(hub, timeout: .seconds(5)) else { await client.send(Self.error(502, "The local proxy is not reachable.")); return }
        defer { local.close() }
        guard await local.send(head.rewritten(key: nil) + body) else { await client.send(Self.error(502, "The local proxy is not reachable.")); return }
        let hubReader = Reader(local)
        guard let respHead = await hubReader.head(limit: Self.headLimit) else { await client.send(Self.error(502, "The local proxy closed the connection.")); return }
        let status = Self.status(respHead)
        var buffered = respHead + hubReader.drain()

        if head.method == "POST", Self.inferencePaths.contains(head.route), !(200..<300).contains(status) {
            let length = Self.contentLength(respHead)
            var ended = false
            while buffered.count - respHead.count < min(length ?? .max, FallbackClassifier.bodyLimit + 1) {
                guard let more = await local.receive() else { ended = true; break }
                buffered += more
            }
            let localBody = buffered.dropFirst(respHead.count)
            if (ended || length != nil), localBody.count <= FallbackClassifier.bodyLimit,
               FallbackClassifier.shouldFallBack(status: status, body: Data(localBody)),
               await replay(client, head: head, body: body) { return }
        }
        events(.servedLocal)
        guard await client.send(buffered) else { return }
        await Self.pump(local, client)
    }

    /// True when a peer response was delivered; false means the caller sends the local response.
    private func replay(_ client: Conn, head: RequestHead, body: Data) async -> Bool {
        guard let peer = peerTarget(), gate.permits(peer.key) else { events(.peerUnreachable); return false }
        guard let conn = await Conn.open(.unix(path: peer.socketPath), timeout: .seconds(2)) else { events(.peerUnreachable); return false }
        defer { conn.close() }
        let reader = Reader(conn)
        // Rechecked after the socket opens; only one send per key awaits its answer at a time.
        guard await gate.admit(peer.key) else { events(.peerUnreachable); return false }
        // A peer that accepts but never starts answering is cut off so the client still gets the local error.
        let deadline = Task { [peerHeadTimeout] in
            try? await Task.sleep(for: peerHeadTimeout)
            if !Task.isCancelled { conn.cancel() }
        }
        let sent = await conn.send(head.rewritten(key: peer.key) + body)
        let respHead = sent ? await reader.head(limit: Self.headLimit) : nil
        deadline.cancel()
        let rejected = respHead.map { [401, 403].contains(Self.status($0)) } ?? false
        if rejected { gate.reject(peer.key) }
        gate.release(peer.key)
        guard let respHead else { events(.peerUnreachable); return false }
        if rejected { events(.peerKeyRejected); return false }
        events(.fellBack(path: head.route))
        guard await client.send(respHead + reader.drain()) else { return true }
        await Self.pump(conn, client)
        return true
    }

    private func pipeUpgrade(_ client: Conn, _ reader: Reader, head: Data) async {
        guard let local = await Conn.open(hub, timeout: .seconds(5)) else { await client.send(Self.error(502, "The local proxy is not reachable.")); return }
        defer { local.close() }
        events(.servedLocal)
        guard await local.send(head + reader.drain()) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await Self.pump(client, local) }
            group.addTask { await Self.pump(local, client) }
            await group.next(); local.cancel(); client.cancel()
        }
    }

    // MARK: - Framing helpers

    enum Body { case ok(Data), tooLarge, invalid }

    /// Keeps the client's framing (Content-Length or chunked) byte-for-byte; counts decoded size for the cap.
    private func readBody(_ r: Reader, _ head: RequestHead) async -> Body {
        if let te = head.value("transfer-encoding") {
            guard te.lowercased() == "chunked" else { return .invalid }
            var raw = Data(), total = 0
            while true {
                guard let line = await r.line() else { return .invalid }
                raw += line
                let sizeText = String(decoding: line.dropLast(2), as: UTF8.self).split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                guard let size = Int(sizeText, radix: 16), size >= 0 else { return .invalid }
                if size == 0 {
                    while true { guard let t = await r.line() else { return .invalid }; raw += t; if t.count == 2 { return .ok(raw) } }
                }
                total += size
                guard total <= Self.bodyLimit else { return .tooLarge }
                guard let chunk = await r.bytes(size + 2), chunk.suffix(2) == Data("\r\n".utf8) else { return .invalid }
                raw += chunk
            }
        }
        let rawLength = head.value("content-length") ?? "0"
        guard !rawLength.isEmpty, rawLength.allSatisfy({ $0.isASCII && $0.isNumber }), let length = Int(rawLength) else { return .invalid }
        guard length <= Self.bodyLimit else { return .tooLarge }
        guard let data = await r.bytes(length) else { return .invalid }
        return .ok(data)
    }

    static func status(_ head: Data) -> Int {
        let line = String(decoding: head.prefix(64), as: UTF8.self).split(separator: " ")
        return line.count > 1 ? Int(line[1]) ?? 0 : 0
    }

    static func contentLength(_ head: Data) -> Int? {
        for line in String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" { return Int(parts[1].trimmingCharacters(in: .whitespaces)) }
        }
        return nil
    }

    static func error(_ status: Int, _ message: String) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": ["message": message, "type": "front_door_error"]])) ?? Data()
        return Data("HTTP/1.1 \(status) Error\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }

    static func pump(_ from: Conn, _ to: Conn) async {
        while let data = await from.receive() { guard await to.send(data) else { return } }
    }
}

/// The parsed request head. Only the head is parsed; the body is carried as raw bytes.
struct RequestHead {
    let method: String, target: String, version: String
    let headers: [(name: String, value: String)]
    var route: String { String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }

    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        while lines.last == "" { lines.removeLast() }
        guard let first = lines.first?.split(separator: " ", omittingEmptySubsequences: false), first.count == 3,
              first[1].hasPrefix("/"), first[2].hasPrefix("HTTP/1.") else { return nil }
        method = String(first[0]); target = String(first[1]); version = String(first[2])
        var parsed: [(String, String)] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex, !line.hasPrefix(" "), !line.hasPrefix("\t") else { return nil }
            parsed.append((String(line[..<colon]), String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
        }
        headers = parsed
    }

    func value(_ name: String) -> String? { headers.first { $0.name.lowercased() == name }?.value }

    /// For the hub (`key == nil`): only `Connection: close` is forced. For the peer: hop-by-hop
    /// headers are dropped and the client's `x-api-key` / Bearer credential becomes the peer key.
    func rewritten(key: String?) -> Data {
        let named = Set((value("connection") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        var out = "\(method) \(target) \(version)\r\n"
        for (name, value) in headers {
            let lower = name.lowercased()
            if lower == "connection" || lower == "keep-alive" || lower == "proxy-connection" { continue }
            if let key {
                if FrontDoor.hopByHop.contains(lower) || named.contains(lower) { continue }
                if lower == "x-api-key" { out += "\(name): \(key)\r\n"; continue }
                if lower == "authorization", value.lowercased().hasPrefix("bearer ") { out += "\(name): Bearer \(key)\r\n"; continue }
            }
            out += "\(name): \(value)\r\n"
        }
        return Data((out + "Connection: close\r\n\r\n").utf8)
    }
}

/// Buffered reads over one connection.
final class Reader: @unchecked Sendable {
    let conn: Conn
    private var buffer = Data()
    private(set) var overflow = false
    init(_ conn: Conn) { self.conn = conn }

    func head(limit: Int) async -> Data? {
        let marker = Data("\r\n\r\n".utf8)
        while true {
            if let r = buffer.range(of: marker) {
                guard r.upperBound <= limit else { overflow = true; return nil }
                defer { buffer = Data(buffer[r.upperBound...]) }
                return Data(buffer[..<r.upperBound])
            }
            guard buffer.count <= limit else { overflow = true; return nil }
            guard let more = await conn.receive() else { return nil }
            buffer += more
        }
    }

    /// One CRLF-terminated line including the CRLF.
    func line() async -> Data? {
        let crlf = Data("\r\n".utf8)
        while true {
            if let r = buffer.range(of: crlf) { defer { buffer = Data(buffer[r.upperBound...]) }; return Data(buffer[..<r.upperBound]) }
            guard buffer.count <= 4096, let more = await conn.receive() else { return nil }
            buffer += more
        }
    }

    func bytes(_ n: Int) async -> Data? {
        while buffer.count < n { guard let more = await conn.receive() else { return nil }; buffer += more }
        defer { buffer = Data(buffer[n...]) }
        return Data(buffer[..<n])
    }

    func drain() -> Data { defer { buffer = Data() }; return buffer }
}

/// Async wrapper over one NWConnection.
final class Conn: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.t3-proxy.front-door.conn")
    init(_ connection: NWConnection) { self.connection = connection }

    func start() { connection.start(queue: queue) }

    /// Nil when the endpoint refuses, is missing, or is not ready within `timeout`.
    static func open(_ endpoint: NWEndpoint, timeout: Duration) async -> Conn? {
        let conn = Conn(NWConnection(to: endpoint, using: .tcp))
        let ready: Bool = await withCheckedContinuation { cont in
            let once = Once()
            conn.connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { cont.resume(returning: true) }
                case .failed, .waiting, .cancelled: once.run { cont.resume(returning: false) }
                default: break
                }
            }
            conn.start()
            Task { try? await Task.sleep(for: timeout); once.run { cont.resume(returning: false) } }
        }
        if !ready { conn.cancel(); return nil }
        return conn
    }

    /// Nil on end of stream or error.
    func receive() async -> Data? {
        await withCheckedContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                cont.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    @discardableResult func send(_ data: Data) async -> Bool {
        await withCheckedContinuation { cont in
            connection.send(content: data, completion: .contentProcessed { cont.resume(returning: $0 == nil) })
        }
    }

    /// Half-closes after pending writes, then cancels.
    func close() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        queue.asyncAfter(deadline: .now() + 5) { [connection] in connection.cancel() }
    }

    func cancel() { connection.cancel() }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        let first = lock.withLock { () -> Bool in defer { done = true }; return !done }
        if first { body() }
    }
}
