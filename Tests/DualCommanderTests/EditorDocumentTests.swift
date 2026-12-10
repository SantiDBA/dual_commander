import XCTest
@testable import DualCommander

/// VE-6: editor document load/save rules, run against the local provider.
@MainActor
final class EditorDocumentTests: XCTestCase {
    let local = LocalProvider()
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-ed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func file(_ name: String, _ bytes: [UInt8]) throws -> String {
        let p = dir.appendingPathComponent(name).path
        try Data(bytes).write(to: URL(fileURLWithPath: p))
        return p
    }

    private func open(_ path: String, limit: Int = FileDocumentLoader.viewerLimit) async -> EditorDocument {
        let d = EditorDocument(provider: local, path: path, limit: limit)
        await d.load()
        return d
    }

    func testLoadsTextAndRemembersFormat() async throws {
        let d = await open(try file("a.txt", [0x63, 0x61, 0x66, 0xE9]))
        XCTAssertEqual(d.state, .ready)
        XCTAssertEqual(d.text, "café")
        XCTAssertEqual(d.format, .latin1)
        XCTAssertFalse(d.isDirty)
    }

    func testRefusesBinaryFiles() async throws {
        let d = await open(try file("a.bin", [0x7F, 0x45, 0x00, 0x01]))
        guard case .failed = d.state else { return XCTFail("expected failure, got \(d.state)") }
    }

    func testRefusesFilesOverTheLimit() async throws {
        let d = await open(try file("big.txt", Array(repeating: 0x61, count: 11)), limit: 10)
        guard case .failed = d.state else { return XCTFail("expected failure, got \(d.state)") }
    }

    func testSaveKeepsOriginalEncodingAndClearsDirty() async throws {
        let p = try file("a.txt", [0x63, 0x61, 0x66, 0xE9])
        let d = await open(p)
        d.markEdited()
        XCTAssertTrue(d.isDirty)
        let r = await d.save("cafés")
        XCTAssertEqual(r, .saved)
        XCTAssertFalse(d.isDirty)
        XCTAssertEqual(FileManager.default.contents(atPath: p), Data([0x63, 0x61, 0x66, 0xE9, 0x73]))
    }

    func testSaveDetectsChangeOnDiskAndOverwriteForces() async throws {
        let p = try file("a.txt", Array("one".utf8))
        let d = await open(p)
        try Data("someone else".utf8).write(to: URL(fileURLWithPath: p))
        d.markEdited()
        let r = await d.save("mine")
        XCTAssertEqual(r, .changedOnDisk)
        XCTAssertEqual(FileManager.default.contents(atPath: p), Data("someone else".utf8))
        XCTAssertTrue(d.isDirty)

        let forced = await d.save("mine", overwrite: true)
        XCTAssertEqual(forced, .saved)
        XCTAssertEqual(FileManager.default.contents(atPath: p), Data("mine".utf8))
        // The new stamp is the baseline: a second save does not report a conflict.
        let again = await d.save("mine again")
        XCTAssertEqual(again, .saved)
    }

    func testUnencodableTextFailsAndLeavesFileAlone() async throws {
        let p = try file("a.txt", [0x63, 0x61, 0x66, 0xE9])
        let d = await open(p)
        let r = await d.save("check ✓")
        guard case .failed = r else { return XCTFail("expected failure, got \(r)") }
        XCTAssertEqual(FileManager.default.contents(atPath: p), Data([0x63, 0x61, 0x66, 0xE9]))
    }

    func testEditDuringSaveKeepsDocumentDirty() async throws {
        let d = await open(try file("a.txt", Array("x".utf8)))
        d.markEdited()
        let pending = Task { await d.save("y") }
        await Task.yield()   // let the save start and suspend on I/O
        d.markEdited()       // typed while the save was in flight
        _ = await pending.value
        XCTAssertTrue(d.isDirty)
    }
}
