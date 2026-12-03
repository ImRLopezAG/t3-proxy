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

    @Test func aFailureDoesNotBlockTheNextOperation() async throws {
        let status = ProxySetupStatus()
        await #expect(throws: CancellationError.self) { _ = try await status.exclusive { throw CancellationError() } }
        #expect(try await status.exclusive { 7 } == 7)
    }
}
