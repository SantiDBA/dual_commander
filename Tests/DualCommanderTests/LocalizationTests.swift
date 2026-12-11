import XCTest
@testable import DualCommander

/// FEAT-10: the UI's English literals are the localization keys; `Localization/es.lproj`
/// holds the Spanish table that `scripts/build_app.sh` copies into the app bundle.
final class LocalizationTests: XCTestCase {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../..").standardized
    static let spanishURL = repo.appendingPathComponent("Localization/es.lproj/Localizable.strings")

    static func table(_ url: URL) throws -> [String: String] {
        guard let d = NSDictionary(contentsOf: url) as? [String: String] else {
            throw XCTSkip("cannot parse \(url.path)") // reported as a failure by the parse test below
        }
        return d
    }

    /// One UI string found in the sources: its literal parts and the interpolations between them.
    struct SourceKey: Hashable {
        let parts: [String]
        let file: String
        var display: String { parts.joined(separator: "\\(…)") }
        var hasLetters: Bool { parts.joined().contains { $0.isLetter } }
        /// Matches the SwiftUI/Foundation key: each interpolation becomes a format specifier.
        var regex: NSRegularExpression {
            let spec = "%(?:[0-9]+\\$)?(?:@|lld|ld|d|lf|f)"
            let body = parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: spec)
            return try! NSRegularExpression(pattern: "^" + body + "$")
        }
        func matches(_ key: String) -> Bool {
            regex.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil
        }
    }

    /// Calls whose first string literal is a localized key (LocalizedStringKey or String.LocalizationValue).
    static let anchors = try! NSRegularExpression(pattern:
        "(?:\\b(?:Text|Button|Toggle|TextField|SecureField|Section|Label|Menu|CommandMenu|Picker|Stepper|TableColumn|"
        + "Window|WindowGroup|ProgressView|LocalizedStringKey|alert|confirmationDialog|help|navigationTitle)\\(\\s*"
        + "|String\\(localized:\\s*|\\bkey\\(\"[^\"]*\",\\s*)\"")

    /// Parses the Swift string literal that starts right after `start` (the opening quote).
    static func literal(_ s: [Character], from start: Int) -> [String]? {
        var parts = [""]
        var i = start
        while i < s.count {
            let c = s[i]
            if c == "\"" { return parts }
            if c == "\\" && i + 1 < s.count {
                let n = s[i + 1]
                if n == "(" {
                    // Skip a balanced interpolation, including nested string literals.
                    var depth = 1, j = i + 2, inString = false
                    while j < s.count && depth > 0 {
                        let d = s[j]
                        if inString {
                            if d == "\\" { j += 1 } else if d == "\"" { inString = false }
                        } else if d == "\"" { inString = true }
                        else if d == "(" { depth += 1 }
                        else if d == ")" { depth -= 1 }
                        j += 1
                    }
                    parts.append("")
                    i = j
                    continue
                }
                switch n {
                case "n": parts[parts.count - 1].append("\n")
                case "t": parts[parts.count - 1].append("\t")
                default: parts[parts.count - 1].append(n)
                }
                i += 2
                continue
            }
            if c == "\n" { return nil }
            parts[parts.count - 1].append(c)
            i += 1
        }
        return nil
    }

    static func sourceKeys() throws -> [SourceKey] {
        let root = repo.appendingPathComponent("Sources/DualCommander")
        let files = FileManager.default.enumerator(atPath: root.path)!.compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") }
        var out: [SourceKey] = []
        for f in files {
            let text = try String(contentsOf: root.appendingPathComponent(f), encoding: .utf8)
            let chars = Array(text)
            let ns = text as NSString
            for m in anchors.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                // Convert the UTF-16 match end to a Character index.
                let end = text.index(text.startIndex, offsetBy: 0)
                let utf16End = String.Index(utf16Offset: m.range.location + m.range.length, in: text)
                let charIndex = text.distance(from: end, to: utf16End)
                if let parts = literal(chars, from: charIndex) {
                    let k = SourceKey(parts: parts, file: f)
                    if k.hasLetters { out.append(k) }
                }
            }
        }
        return out
    }

    /// Values the model shows through `String(localized:)` that the scanner cannot see as literals.
    static var enumLabels: [String] {
        SyncDirection.allCases.map(\.labelKey) + BulkRenameRule.CaseChange.allCases.map(\.labelKey)
    }

    func testSpanishTableParses() throws {
        let raw = try String(contentsOf: Self.spanishURL, encoding: .utf8)
        XCTAssertNotNil(NSDictionary(contentsOf: Self.spanishURL), "es.lproj/Localizable.strings must parse")
        XCTAssertGreaterThan(try Self.table(Self.spanishURL).count, 150)
        XCTAssertFalse(raw.isEmpty)
    }

    func testEveryUIStringHasASpanishTranslation() throws {
        let es = try Self.table(Self.spanishURL)
        let keys = try Self.sourceKeys()
        XCTAssertGreaterThan(keys.count, 150, "the scanner should find the UI strings")
        let missing = keys.filter { k in !es.keys.contains(where: k.matches) }
        XCTAssertEqual(Set(missing.map { "\($0.file): \($0.display)" }).sorted(), [])
        for label in Self.enumLabels { XCTAssertNotNil(es[label], "missing enum label \(label)") }
    }

    func testNoStaleSpanishEntries() throws {
        let es = try Self.table(Self.spanishURL)
        let keys = try Self.sourceKeys()
        let labels = Set(Self.enumLabels)
        let stale = es.keys.filter { k in !labels.contains(k) && !keys.contains(where: { $0.matches(k) }) }
        XCTAssertEqual(stale.sorted(), [])
    }

    func testFormatSpecifiersAgree() throws {
        let spec = try NSRegularExpression(pattern: "%(?:[0-9]+\\$)?(@|lld|ld|d|lf|f)")
        func types(_ s: String) -> [String] {
            spec.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { (s as NSString).substring(with: $0.range(at: 1)) }
        }
        for (k, v) in try Self.table(Self.spanishURL) {
            XCTAssertEqual(types(k).sorted(), types(v).sorted(), "specifiers differ for \(k)")
            XCTAssertFalse(v.isEmpty, "empty translation for \(k)")
        }
    }

    func testSpanishBundleResolvesKeys() throws {
        let lproj = try XCTUnwrap(Bundle(url: Self.spanishURL.deletingLastPathComponent()))
        XCTAssertEqual(lproj.localizedString(forKey: "Cancel", value: nil, table: nil), "Cancelar")
        XCTAssertEqual(lproj.localizedString(forKey: "Copy to Other Pane", value: nil, table: nil), "Copiar al otro panel")
        let format = lproj.localizedString(forKey: "%lld queued", value: nil, table: nil)
        XCTAssertEqual(String(format: format, 3), "3 en cola")
    }

    func testEnglishStaysTheDefaultWithoutATable() {
        // Tests run outside the app bundle: lookups fall back to the English key.
        XCTAssertEqual(SyncDirection.leftToRight.label, "Left → Right")
        XCTAssertEqual(BulkRenameRule.CaseChange.upper.label, "UPPERCASE")
    }

    func testBuildScriptShipsTheLocalizations() throws {
        let script = try String(contentsOf: Self.repo.appendingPathComponent("scripts/build_app.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("Localization/"), "build_app.sh must copy the .lproj folders")
        XCTAssertTrue(script.contains("CFBundleLocalizations"))
        XCTAssertTrue(script.contains("<string>es</string>"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.repo.appendingPathComponent("Localization/en.lproj/Localizable.strings").path))
    }
}
