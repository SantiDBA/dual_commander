import XCTest
@testable import DualCommander

final class FileDocumentLoaderTests: XCTestCase {
    private func text(_ data: Data, truncated: Bool = false) -> (String, String.Encoding)? {
        if case let .text(s, enc) = FileDocumentLoader.classify(data, truncated: truncated) { return (s, enc) }
        return nil
    }

    func testEmptyFileIsUTF8Text() {
        let r = text(Data())
        XCTAssertEqual(r?.0, "")
        XCTAssertEqual(r?.1, .utf8)
    }

    func testUTF8() {
        let r = text(Data("café ✓\n".utf8))
        XCTAssertEqual(r?.0, "café ✓\n")
        XCTAssertEqual(r?.1, .utf8)
    }

    func testUTF8BOMIsStripped() {
        let r = text(Data([0xEF, 0xBB, 0xBF]) + Data("hi".utf8))
        XCTAssertEqual(r?.0, "hi")
        XCTAssertEqual(r?.1, .utf8)
    }

    func testUTF16LittleEndianBOM() {
        // "hé" in UTF-16LE with BOM; contains NUL bytes but must not be binary.
        let r = text(Data([0xFF, 0xFE, 0x68, 0x00, 0xE9, 0x00]))
        XCTAssertEqual(r?.0, "hé")
        XCTAssertEqual(r?.1, .utf16)
    }

    func testUTF16BigEndianBOM() {
        let r = text(Data([0xFE, 0xFF, 0x00, 0x68, 0x00, 0xE9]))
        XCTAssertEqual(r?.0, "hé")
        XCTAssertEqual(r?.1, .utf16)
    }

    func testLatin1Fallback() {
        // "café" in ISO Latin-1: 0xE9 alone is invalid UTF-8.
        let r = text(Data([0x63, 0x61, 0x66, 0xE9]))
        XCTAssertEqual(r?.0, "café")
        XCTAssertEqual(r?.1, .isoLatin1)
    }

    func testNULMeansBinary() {
        XCTAssertEqual(FileDocumentLoader.classify(Data([0x7F, 0x45, 0x4C, 0x46, 0x00, 0x01])), .binary)
    }

    func testTruncatedUTF8CutMidCharacterStaysUTF8() {
        // "aé" with the last byte of "é" cut off by the read cap.
        let r = text(Data([0x61, 0xC3]), truncated: true)
        XCTAssertEqual(r?.0, "a")
        XCTAssertEqual(r?.1, .utf8)
    }

    func testHexDumpMatchesHexdumpC() {
        var bytes = Array("Hello, world!\n".utf8)
        bytes += [0x00, 0x01, 0x7F, 0xFF, 0xC3, 0xA9]
        let expected = """
            00000000  48 65 6c 6c 6f 2c 20 77  6f 72 6c 64 21 0a 00 01  |Hello, world!...|
            00000010  7f ff c3 a9                                       |....|

            """
        XCTAssertEqual(FileDocumentLoader.hexDump(Data(bytes)), expected)
    }

    func testHexDumpRespectsLimit() {
        let dump = FileDocumentLoader.hexDump(Data(repeating: 0x41, count: 100), limit: 32)
        XCTAssertEqual(dump.split(separator: "\n").count, 2)
    }

    func testReadPrefixReportsTruncation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-fdl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.txt")
        try Data(repeating: 0x61, count: 10).write(to: f)

        let small = try FileDocumentLoader.readLocalPrefix(f.path, maxBytes: 10)
        XCTAssertEqual(small.data.count, 10)
        XCTAssertFalse(small.truncated)

        let cut = try FileDocumentLoader.readLocalPrefix(f.path, maxBytes: 4)
        XCTAssertEqual(cut.data.count, 4)
        XCTAssertTrue(cut.truncated)
    }

    func testReadPrefixRejectsFIFOWithoutBlocking() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-fdl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fifo = dir.appendingPathComponent("pipe").path
        XCTAssertEqual(mkfifo(fifo, 0o644), 0)
        XCTAssertThrowsError(try FileDocumentLoader.readLocalPrefix(fifo, maxBytes: 10))
    }
}
