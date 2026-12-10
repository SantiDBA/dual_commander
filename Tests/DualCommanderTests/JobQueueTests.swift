import XCTest
@testable import DualCommander

/// A latch a job can wait on until the test opens it.
@MainActor
final class Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
}

/// USE-1: file operations queue up behind each other instead of being refused.
@MainActor
final class JobQueueTests: XCTestCase {
    private func until(_ cond: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !cond() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(cond(), "condition not reached", file: file, line: line)
    }

    func testFileJobsRunOneAtATimeInOrder() async {
        let m = AppModel()
        let g1 = Gate(), g2 = Gate()
        var log: [String] = []
        m.enqueue("first") { log.append("1 start"); await g1.wait(); log.append("1 end") }
        m.enqueue("second") { log.append("2 start"); await g2.wait(); log.append("2 end") }
        await until { log == ["1 start"] }
        XCTAssertEqual(m.busyMessage, "first")
        XCTAssertEqual(m.queuedJobs.map(\.message), ["second"])
        g1.release()
        await until { log.count == 3 }
        XCTAssertEqual(log, ["1 start", "1 end", "2 start"])
        XCTAssertTrue(m.queuedJobs.isEmpty)
        g2.release()
        await until { !m.isBusy }
        XCTAssertNil(m.busyMessage)
    }

    func testCancellingAQueuedJobDropsItWithoutRunning() async {
        let m = AppModel()
        let g = Gate()
        var ran = false
        m.enqueue("running") { await g.wait() }
        m.enqueue("queued") { ran = true }
        await until { m.busyMessage == "running" }
        m.cancelJob(m.queuedJobs[0].id)
        XCTAssertTrue(m.queuedJobs.isEmpty)
        XCTAssertEqual(m.busyMessage, "running", "the running job is untouched")
        g.release()
        await until { !m.isBusy }
        XCTAssertFalse(ran)
    }

    func testCancellingTheRunningJobStartsTheNext() async {
        let m = AppModel()
        var second = false
        m.enqueue("long") { try await Task.sleep(nanoseconds: 30_000_000_000) }
        m.enqueue("next") { second = true }
        await until { m.busyMessage == "long" }
        m.cancelCurrentOperation()
        await until { second }
        await until { !m.isBusy }
        XCTAssertNil(m.errorMessage, "a cancellation is not an error")
    }

    func testConnectsAreNotBlockedByFileJobs() async {
        let m = AppModel()
        let g = Gate()
        var connected = false
        m.enqueue("copy") { await g.wait() }
        m.enqueue("connect", lane: .connect) { connected = true }
        await until { connected }
        XCTAssertEqual(m.busyMessage, "copy")
        g.release()
        await until { !m.isBusy }
    }

    func testFailedJobReportsAndTheQueueContinues() async {
        let m = AppModel()
        var second = false
        m.enqueue("bad") { throw AppError("boom") }
        m.enqueue("good") { second = true }
        await until { second }
        XCTAssertEqual(m.errorMessage, "boom")
    }

    func testFunctionKeysStayAvailableWhileBusy() async {
        let m = AppModel()
        let g = Gate()
        m.enqueue("copy") { await g.wait() }
        await until { m.isBusy }
        m.requestMkdir()
        XCTAssertTrue(m.showMkdir, "F7 is not refused while a copy runs")
        g.release()
        await until { !m.isBusy }
    }
}
