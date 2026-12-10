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
