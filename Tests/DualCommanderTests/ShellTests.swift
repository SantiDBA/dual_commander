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
}
