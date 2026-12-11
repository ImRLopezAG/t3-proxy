import Foundation
import Testing
@testable import T3ProxyCore

@Suite struct PeerAccessKeyTests {
    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-peerkey-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func mintedKeysAreRandomAndURLSafe() {
        let a = PeerAccessKey.mint(), b = PeerAccessKey.mint()
        #expect(a != b && a.count >= 43)
        #expect(a.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil)
    }

    @Test func storeReadRemove() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: PeerAccessKeyError.missing) { try PeerAccessKey.read(directory: dir) }
        let key = PeerAccessKey.mint()
        try PeerAccessKey.store(key, directory: dir)
        let mode = try FileManager.default.attributesOfItem(atPath: PeerAccessKey.url(in: dir).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try PeerAccessKey.read(directory: dir) == key)
        let r = PeerCommand.run("peer-key", stdin: Data(), authDir: dir, supportDir: dir)
        #expect(r.status == 0 && String(decoding: r.output, as: UTF8.self) == key + "\n")
        try PeerAccessKey.remove(directory: dir)
        #expect(PeerCommand.run("peer-key", stdin: Data(), authDir: dir, supportDir: dir).status == 3)
    }

    @Test func aWiderModeIsRejected() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try PeerAccessKey.store(PeerAccessKey.mint(), directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: PeerAccessKey.url(in: dir).path)
        #expect(throws: PeerAccessKeyError.insecure) { try PeerAccessKey.read(directory: dir) }
        let r = PeerCommand.run("peer-key", stdin: Data(), authDir: dir, supportDir: dir)
        #expect(r.status == 4 && r.output.isEmpty)
    }

    @Test func aSymlinkIsRejected() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("elsewhere")
        try Data("k".utf8).write(to: real)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
        try FileManager.default.createSymbolicLink(at: PeerAccessKey.url(in: dir), withDestinationURL: real)
        #expect(PeerCommand.run("peer-key", stdin: Data(), authDir: dir, supportDir: dir).status == 4)
    }
}
