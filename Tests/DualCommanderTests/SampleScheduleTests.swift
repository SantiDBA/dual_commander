import XCTest
@testable import DualCommander

/// PERF-3: progress sampling is cheap for single files and backs off for remote trees.
final class SampleScheduleTests: XCTestCase {
    func testRemoteTreeSamplingBacksOffToACap() {
        var s = Transfer.sampleSchedule(remote: true, directory: true)
        let seq = (0..<7).map { _ in s.next() }
        XCTAssertEqual(seq, [1.0, 1.5, 2.25, 3.375, 5.0, 5.0, 5.0])
    }

    func testRemoteSingleFileSamplesAtAFixedFastRate() {
        var s = Transfer.sampleSchedule(remote: true, directory: false)
        XCTAssertEqual((0..<4).map { _ in s.next() }, [0.5, 0.5, 0.5, 0.5])
        XCTAssertEqual(Transfer.sampleKind(remote: true, directory: false), .stat)
        XCTAssertEqual(Transfer.sampleKind(remote: true, directory: true), .tree)
    }

    func testLocalSamplingStaysFixed() {
        var s = Transfer.sampleSchedule(remote: false, directory: true)
        XCTAssertEqual((0..<3).map { _ in s.next() }, [0.5, 0.5, 0.5])
    }
}
