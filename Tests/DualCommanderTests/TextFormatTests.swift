import XCTest
@testable import DualCommander

/// VE-3: the editor saves in the encoding (and BOM / byte order) the file was read with.
final class TextFormatTests: XCTestCase {
    private func roundTrip(_ bytes: [UInt8], edit: (String) -> String) throws -> (TextFormat, [UInt8]) {
        let data = Data(bytes)
        let (text, format) = try XCTUnwrap(TextFormat.decode(data))
        let out = try XCTUnwrap(format.encode(edit(text)))
        return (format, [UInt8](out))
    }

    func testLatin1StaysLatin1() throws {
        // "café" in ISO Latin-1, edited to "cafés".
        let (f, out) = try roundTrip([0x63, 0x61, 0x66, 0xE9]) { $0 + "s" }
        XCTAssertEqual(f, .latin1)
        XCTAssertEqual(out, [0x63, 0x61, 0x66, 0xE9, 0x73])
    }

    func testUTF8WithoutBOMStaysWithoutBOM() throws {
        let (f, out) = try roundTrip(Array("é".utf8)) { $0 }
        XCTAssertEqual(f, .utf8(bom: false))
        XCTAssertEqual(out, [0xC3, 0xA9])
    }

    func testUTF8BOMIsKept() throws {
        let (f, out) = try roundTrip([0xEF, 0xBB, 0xBF, 0x61]) { $0 + "b" }
        XCTAssertEqual(f, .utf8(bom: true))
        XCTAssertEqual(out, [0xEF, 0xBB, 0xBF, 0x61, 0x62])
    }

    func testUTF16LittleEndianKeepsByteOrder() throws {
        let (f, out) = try roundTrip([0xFF, 0xFE, 0x68, 0x00]) { $0 + "é" }
        XCTAssertEqual(f, .utf16LE)
        XCTAssertEqual(out, [0xFF, 0xFE, 0x68, 0x00, 0xE9, 0x00])
    }

    func testUTF16BigEndianKeepsByteOrder() throws {
        let (f, out) = try roundTrip([0xFE, 0xFF, 0x00, 0x68]) { $0 + "é" }
        XCTAssertEqual(f, .utf16BE)
        XCTAssertEqual(out, [0xFE, 0xFF, 0x00, 0x68, 0x00, 0xE9])
    }

    func testCRLFLineEndingsSurvive() throws {
        let (_, out) = try roundTrip(Array("a\r\nb\r\n".utf8)) { $0 }
        XCTAssertEqual(out, Array("a\r\nb\r\n".utf8))
    }

    func testLatin1CannotEncodeCharactersOutsideIt() throws {
        XCTAssertNil(TextFormat.latin1.encode("✓"))
    }

    func testBinaryIsNotDecoded() {
        XCTAssertNil(TextFormat.decode(Data([0x7F, 0x45, 0x00, 0x01])))
    }
}
