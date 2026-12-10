import Foundation

enum FileContent: Equatable {
    case text(String, String.Encoding)
    case binary
}

/// Pure helpers for the F3 viewer: decide text vs binary, decode, and hex-dump.
enum FileDocumentLoader {
    /// Largest prefix of a file the viewer reads.
    static let viewerLimit = 8 * 1024 * 1024
    /// Hex mode renders at most this many bytes (a full 8 MiB dump is ~35 MB of text).
    static let hexLimit = 1024 * 1024

    /// Classifies file bytes. Order: UTF-16 BOM, UTF-8 (BOM stripped), NUL byte → binary,
    /// ISO Latin-1 fallback. `truncated` means `data` is a prefix, so a multi-byte
    /// character cut at the end must not make valid UTF-8/UTF-16 look invalid.
    static func classify(_ data: Data, truncated: Bool = false) -> FileContent {
        if data.isEmpty { return .text("", .utf8) }
        let b = [UInt8](data.prefix(3))

        if b.count >= 2, (b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF) {
            let even = truncated && data.count % 2 == 1 ? data.dropLast() : data
            if let s = String(data: even, encoding: .utf16) { return .text(s, .utf16) }
        }

        if !data.contains(0) {
            var body = data
            if b.count == 3, b == [0xEF, 0xBB, 0xBF] { body = data.dropFirst(3) }
            // Allow up to 3 bytes of an incomplete trailing UTF-8 sequence in a prefix.
            for cut in 0...(truncated ? min(3, body.count) : 0) {
                if let s = String(data: body.dropLast(cut), encoding: .utf8) { return .text(s, .utf8) }
            }
            if let s = String(data: data, encoding: .isoLatin1) { return .text(s, .isoLatin1) }
        }
        return .binary
    }

    /// `hexdump -C` layout: offset, 16 bytes in two groups of 8, ASCII column.
    static func hexDump(_ data: Data, limit: Int = hexLimit) -> String {
        let bytes = [UInt8](data.prefix(limit))
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity((bytes.count / 16 + 1) * 79)
        func hex(_ v: UInt8) { out.append(digits[Int(v >> 4)]); out.append(digits[Int(v & 0xF)]) }

        var offset = 0
        while offset < bytes.count {
            let line = bytes[offset..<min(offset + 16, bytes.count)]
            for shift in stride(from: 28, through: 0, by: -4) {
                out.append(digits[(offset >> shift) & 0xF])
            }
            out += Array("  ".utf8)
            for i in 0..<16 {
                if i < line.count { hex(line[line.startIndex + i]); out.append(0x20) }
                else { out += Array("   ".utf8) }
                if i == 7 { out.append(0x20) }
            }
            out += Array(" |".utf8)
            for v in line { out.append((0x20...0x7E).contains(v) ? v : UInt8(ascii: ".")) }
            out += Array("|\n".utf8)
            offset += 16
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Reads at most `maxBytes` of a local file; `truncated` is true when more exist.
    static func readLocalPrefix(_ path: String, maxBytes: Int = viewerLimit) throws -> (data: Data, truncated: Bool) {
        let name = (path as NSString).lastPathComponent
        // O_NONBLOCK so opening a FIFO cannot hang; then only regular files are read.
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { throw AppError("Cannot open \(name)") }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw AppError("\(name) is not a regular file")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        let data = try h.read(upToCount: maxBytes + 1) ?? Data()
        return data.count > maxBytes ? (data.prefix(maxBytes), true) : (data, false)
    }
}

/// How a text file's bytes were encoded, so the editor can write it back the same way.
enum TextFormat: Equatable {
    case utf8(bom: Bool)
    case utf16LE
    case utf16BE
    case latin1

    var displayName: String {
        switch self {
        case .utf8(let bom): bom ? "UTF-8 (BOM)" : "UTF-8"
        case .utf16LE: "UTF-16 LE"
        case .utf16BE: "UTF-16 BE"
        case .latin1: "ISO Latin-1"
        }
    }

    /// Decodes a whole file (not a prefix) with the same rules as `FileDocumentLoader.classify`.
    /// nil means the bytes are binary.
    static func decode(_ data: Data) -> (String, TextFormat)? {
        guard case let .text(s, enc) = FileDocumentLoader.classify(data) else { return nil }
        let b = [UInt8](data.prefix(3))
        switch enc {
        case .utf16: return (s, b.first == 0xFE ? .utf16BE : .utf16LE)
        case .isoLatin1: return (s, .latin1)
        default: return (s, .utf8(bom: b == [0xEF, 0xBB, 0xBF]))
        }
    }

    /// nil when `text` has characters this encoding cannot represent (only possible for Latin-1).
    func encode(_ text: String) -> Data? {
        switch self {
        case .utf8(let bom): return (bom ? Data([0xEF, 0xBB, 0xBF]) : Data()) + Data(text.utf8)
        case .utf16LE: return text.data(using: .utf16LittleEndian).map { Data([0xFF, 0xFE]) + $0 }
        case .utf16BE: return text.data(using: .utf16BigEndian).map { Data([0xFE, 0xFF]) + $0 }
        case .latin1: return text.data(using: .isoLatin1, allowLossyConversion: false)
        }
    }
}
