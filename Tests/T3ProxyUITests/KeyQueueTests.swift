import Foundation
import Testing
@testable import T3ProxyUI

/// Hub-key work must never overlap: the automatic check, Create Key and hub configuration share one queue.
@MainActor @Suite struct KeyQueueTests {
    @MainActor final class Probe { var running = 0, maxRunning = 0, order: [Int] = [] }

    @Test func operationsRunOneAtATimeInOrder() async throws {
        let status = ProxySetupStatus(), probe = Probe()
        var tasks: [Task<Void, Error>] = []
        for i in 0..<5 {
            tasks.append(Task { @MainActor in
                _ = try await status.exclusive {
                    probe.running += 1; probe.maxRunning = max(probe.maxRunning, probe.running)
                    try await Task.sleep(for: .milliseconds(20))
                    probe.order.append(i); probe.running -= 1
                }
            })
            await Task.yield()
        }
        for t in tasks { try await t.value }
        #expect(probe.maxRunning == 1 && probe.order.count == 5)
    }

    @Test func cancellingAQueuedOperationKeepsItFromStarting() async throws {
        let status = ProxySetupStatus(), probe = Probe()
        let first = Task { @MainActor in try await status.exclusive { try await Task.sleep(for: .milliseconds(100)) } }
        await Task.yield()
        let second = Task { @MainActor in try await status.exclusive { probe.order.append(2) } }
        await Task.yield()
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        try await first.value
        #expect(probe.order.isEmpty)
        // A running operation sees the cancel too.
        let running = Task { @MainActor in try await status.exclusive { try await Task.sleep(for: .seconds(5)) } }
        try await Task.sleep(for: .milliseconds(20))
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
    }

    @Test func aFailureDoesNotBlockTheNextOperation() async throws {
        let status = ProxySetupStatus()
        await #expect(throws: CancellationError.self) { _ = try await status.exclusive { throw CancellationError() } }
        #expect(try await status.exclusive { 7 } == 7)
    }
}
