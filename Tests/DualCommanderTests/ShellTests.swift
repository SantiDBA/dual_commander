import XCTest
@testable import DualCommander

final class ShellTests: XCTestCase {
    func testRunCapturesOutput() async throws {
        let r = try await Shell.run("/bin/sh", ["-c", "printf hi; printf err >&2; exit 3"])
        XCTAssertEqual(r.stdoutString, "hi")
        XCTAssertEqual(r.stderr, "err")
        XCTAssertEqual(r.status, 3)
    }

    func testCancellationTerminatesProcess() async throws {
        let start = Date()
        let task = Task { try await Shell.run("/bin/sleep", ["30"]) }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    /// PERF-7: waiting processes must not each pin GCD threads. With blocking reads, 80
    /// concurrent commands exhausted the pool and deadlocked.
    func testManyConcurrentProcessesRunTogether() async throws {
        let start = Date()
        try await withThrowingTaskGroup(of: Int32.self) { group in
            for _ in 0..<80 { group.addTask { try await Shell.run("/bin/sleep", ["1"]).status } }
            for try await status in group { XCTAssertEqual(status, 0) }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.0)
    }

    func testBinaryStdoutIsKeptIntact() async throws {
        let r = try await Shell.run("/bin/sh", ["-c", "printf 'a\\0b'"])
        XCTAssertEqual(r.stdout, Data([0x61, 0, 0x62]))
    }

    func testLargeInputAndOutputDoNotDeadlock() async throws {
        let input = Data(repeating: 0x41, count: 4 << 20)
        let r = try await Shell.run("/bin/cat", [], input: input)
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(r.stdout, input)
    }
}
