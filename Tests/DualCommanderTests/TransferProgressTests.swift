import XCTest
@testable import DualCommander

final class TransferProgressTests: XCTestCase {
    func testZeroTotalHasZeroFractionAndNoETA() {
        let p = TransferProgress(startedAt: Date(timeIntervalSince1970: 0))
        let s = p.snapshot(now: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(s.fraction, 0)
        XCTAssertNil(s.eta)
    }

    func testFractionThroughputAndETA() {
        let p = TransferProgress(startedAt: Date(timeIntervalSince1970: 0))
        p.setTotal(1000)
        p.beginItem(name: "a", index: 0, count: 2)
        p.advance(200)
        p.finishItem(size: 200)
        p.beginItem(name: "b", index: 1, count: 2)
        p.setCurrent(300)
        let s = p.snapshot(now: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(s.done, 500)
        XCTAssertEqual(s.fraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s.bytesPerSecond ?? 0, 50, accuracy: 1e-9)
        XCTAssertEqual(s.eta ?? 0, 10, accuracy: 1e-9)
        XCTAssertEqual(s.name, "b")
        XCTAssertEqual(s.index, 1)
    }

    func testDoneIsClampedToTotal() {
        let p = TransferProgress(startedAt: Date(timeIntervalSince1970: 0))
        p.setTotal(100)
        p.beginItem(name: "a", index: 0, count: 1)
        p.setCurrent(150)
        let s = p.snapshot(now: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(s.done, 100)
        XCTAssertEqual(s.fraction, 1)
    }

    func testNoThroughputDuringFirstHalfSecond() {
        let p = TransferProgress(startedAt: Date(timeIntervalSince1970: 0))
        p.setTotal(100)
        p.advance(10)
        XCTAssertNil(p.snapshot(now: Date(timeIntervalSince1970: 0.2)).bytesPerSecond)
    }

    func testCancel() {
        let p = TransferProgress()
        XCTAssertFalse(p.isCancelled)
        p.cancel()
        XCTAssertTrue(p.isCancelled)
    }

    func testDurationFormatting() {
        XCTAssertEqual(TransferSnapshot.formatDuration(5), "0:05")
        XCTAssertEqual(TransferSnapshot.formatDuration(65), "1:05")
        XCTAssertEqual(TransferSnapshot.formatDuration(3723), "1:02:03")
    }
}
