import Foundation
import Testing

/// The step 1 close-out grep gate (docs/research/own-sqlite-design.md, section 9, "Close-out grep
/// gate"), over the package's Swift sources:
/// - `import GRDB` and code naming `GRDB.` only in `Sources/PlainSQLite/Backend/` (the step 1
///   backend, until step 2 replaces it) and `Tests/StorageTests/Oracle/` (the GRDB oracles,
///   until step 3);
/// - no `package` declaration in PlainSQLite names a GRDB type: each declaration's full text,
///   across lines and typealiases included, is checked against GRDB 7.12's public type names
///   (read from the checkout) that PlainSQLite does not declare itself, and against `GRDB`;
/// - no bridge left: no `// BRIDGE` marker, `.grdb`, `Database.bridging` or `makeWriter(wrapping:`
///   outside the backend, and no `grdbWriter`, `grdbMigrator` or `StorageWriters` anywhere.
@Suite struct GRDBGateTests {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let allowed = ["Sources/PlainSQLite/Backend/", "Tests/StorageTests/Oracle/"]
    /// This file names what it looks for.
    static let this = "Tests/StorageTests/Contract/GRDBGateTests.swift"

    /// Every Swift file under Sources and Tests: path from the package root, and its code lines
    /// (comment lines dropped) with their numbers.
    static func files() throws -> [(path: String, lines: [(number: Int, text: String)])] {
        var files: [(String, [(Int, String)])] = []
        for folder in ["Sources", "Tests"] {
            let base = root.appending(path: folder)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
                let text = try String(contentsOf: url, encoding: .utf8)
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { index, line in
                    line.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? nil : (index + 1, String(line))
                }
                files.append((path, lines))
            }
        }
        return files
    }

    static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Any import of GRDB: attributed (`@testable`, `@_exported`, `@preconcurrency`, …) and kinded
    /// (`import struct GRDB.DatabaseQueue`) forms included; and any `GRDB.` qualified name.
    static let grdbUse = #"^\s*(@[A-Za-z_]+(\([^)]*\))?\s+)*import\s+((typealias|struct|class|enum|protocol|let|var|func)\s+)?GRDB\b|\bGRDB\.[A-Za-z]"#
    static let bridgeAnywhere = #"//\s*BRIDGE\b|\bgrdbWriter\b|\bgrdbMigrator\b|\bStorageWriters\b|\bregisterGRDB\b"#
    static let bridgeOutsideBackend = #"\.grdb\b|\bbridging\(|makeWriter\(wrapping"#

    @Test func patternsCatchWhatTheyAreFor() {
        for line in ["import GRDB", "@testable import GRDB", "@_exported import GRDB", "@preconcurrency import GRDB",
                     "  @_spi(Internal) @preconcurrency import GRDB", "import struct GRDB.DatabaseQueue", "import class GRDB.DatabasePool"] {
            #expect(Self.matches(Self.grdbUse, in: line), "\(line)")
        }
        #expect(!Self.matches(Self.grdbUse, in: "import GRDBX") && !Self.matches(Self.grdbUse, in: "@preconcurrency import Foundation"))
        #expect(Self.matches(Self.grdbUse, in: "let w: any GRDB.DatabaseWriter"))
        #expect(!Self.matches(Self.grdbUse, in: "import PlainSQLite"))
        #expect(Self.matches(Self.bridgeAnywhere, in: "f(db.grdb) // BRIDGE") && Self.matches(Self.bridgeOutsideBackend, in: "f(db.grdb)"))
        #expect(Self.matches(Self.bridgeAnywhere, in: "database.grdbWriter.read"))
        #expect(Self.matches(Self.bridgeOutsideBackend, in: "Database.bridging(db)"))
        #expect(!Self.matches(Self.bridgeOutsideBackend, in: "SELECT identifier FROM grdb_migrations"))
    }

    @Test func grdbOnlyInTheBackendAndTheOracles() throws {
        let files = try Self.files()
        #expect(files.count > 100, "found the sources at \(Self.root.path)")
        var found: [String] = []
        for file in files where !Self.allowed.contains(where: file.path.hasPrefix) && file.path != Self.this {
            for line in file.lines where line.text.contains("GRDB") && Self.matches(Self.grdbUse, in: line.text)
                && !line.text.contains("GRDB.swift") {
                found.append("\(file.path):\(line.number): \(line.text)")
            }
        }
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    /// GRDB 7.12's public and open type names, from the checkout SwiftPM resolved.
    static func grdbTypeNames() throws -> Set<String> {
        let checkout = root.appending(path: ".build/checkouts/GRDB.swift/GRDB")
        guard let walker = FileManager.default.enumerator(at: checkout, includingPropertiesForKeys: nil) else { return [] }
        var names: Set<String> = []
        let pattern = try NSRegularExpression(
            pattern: #"^\s*(@[A-Za-z_]+(\([^)]*\))?\s+)*(public|open)\s+((final|indirect)\s+)*(class|struct|enum|protocol|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)"#,
            options: [.anchorsMatchLines])
        for case let url as URL in walker where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let name = String(text[Range(match.range(at: 7), in: text)!])
                // Type names are capitalized; this skips a keyword the pattern can catch.
                if name.first?.isUppercase == true { names.insert(name) }
            }
        }
        return names
    }

    /// The type names PlainSQLite declares itself, generic parameters included: inside
    /// PlainSQLite they shadow GRDB's.
    static func ownTypeNames(_ files: [(path: String, lines: [(number: Int, text: String)])]) throws -> Set<String> {
        let pattern = try NSRegularExpression(
            pattern: #"\b(class|struct|enum|protocol|actor|typealias|associatedtype)\s+([A-Za-z_][A-Za-z0-9_]*)|([<,])\s*([A-Z][A-Za-z0-9_]*)\s*[:>,]"#)
        var names: Set<String> = []
        for file in files where file.path.hasPrefix("Sources/PlainSQLite/") {
            for line in file.lines {
                for match in pattern.matches(in: line.text, range: NSRange(line.text.startIndex..., in: line.text)) {
                    let group = match.range(at: 2).location != NSNotFound ? 2 : 4
                    names.insert(String(line.text[Range(match.range(at: group), in: line.text)!]))
                }
            }
        }
        return names
    }

    static let packageDeclaration = #"(^|[\s)])package\s+((static|class|final|nonisolated|override|convenience|required|lazy|mutating|nonmutating|indirect|dynamic|weak|unowned|private\(set\)|fileprivate\(set\)|internal\(set\))\s+)*(func|var|let|init|subscript|typealias|class|struct|enum|protocol|actor|extension|case|associatedtype)\b"#

    /// Every `package` declaration's signature, joined across lines: from the modifier to the
    /// body's `{` (or the end of the statement), with parentheses and brackets balanced.
    static func packageDeclarations(_ lines: [(number: Int, text: String)]) -> [(number: Int, text: String)] {
        var found: [(Int, String)] = []
        var index = 0
        while index < lines.count {
            let first = lines[index]
            guard first.text.contains("package"), matches(packageDeclaration, in: first.text) else { index += 1; continue }
            var text = ""
            var depth = 0
            var next = index
            repeat {
                let line = lines[next].text.components(separatedBy: "//")[0]
                text += (text.isEmpty ? "" : " ") + line
                depth += line.filter { $0 == "(" || $0 == "[" }.count - line.filter { $0 == ")" || $0 == "]" }.count
                next += 1
                let following = next < lines.count ? lines[next].text.trimmingCharacters(in: .whitespaces) : ""
                let continues = ["->", "throws", "rethrows", "async", "where", ")", "]", ".", "&", ":", "="].contains { following.hasPrefix($0) }
                    || text.trimmingCharacters(in: .whitespaces).hasSuffix("=") || text.trimmingCharacters(in: .whitespaces).hasSuffix(",")
                if depth <= 0 && !continues { break }
            } while next < lines.count
            // The signature ends at the body.
            var signature = ""
            var level = 0
            for character in text {
                if character == "(" || character == "[" { level += 1 }
                if character == ")" || character == "]" { level -= 1 }
                if character == "{" && level <= 0 { break }
                signature.append(character)
            }
            found.append((first.number, signature))
            index = next
        }
        return found
    }

    /// The GRDB names a declaration's signature mentions.
    static func grdbNames(in signature: String, grdb: Set<String>) -> [String] {
        let words = signature.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
        return words.filter { $0 == "GRDB" || grdb.contains($0) }
    }

    @Test func packageDeclarationsAreReadWhole() throws {
        let grdb: Set<String> = ["DatabaseQueue", "Configuration", "ValueObservation"]
        let cases: [(String, Bool)] = [
            ("package typealias LeakedQueue = DatabaseQueue", true),
            ("package typealias LeakedQueue =\n    DatabaseQueue", true),
            ("package func open(\n    path: String,\n    configuration: Configuration\n) throws -> Int {\n    0\n}", true),
            ("package func open(path: String)\n    -> DatabaseQueue {\n}", true),
            ("package static var shared: GRDB.Database { fatalError() }", true),
            ("@inlinable package init(queue: some Sendable & ValueObservation<Int>) {}", true),
            ("package final class DatabasePool: DatabaseWriter {\n    let queue: DatabaseQueue\n}", false),
            ("package func read(_ body: (Database) throws -> Int) rethrows -> Int {\n    let q: DatabaseQueue? = nil\n}", false),
            ("init(grdb: GRDB.Database) {}", false),
        ]
        for (code, leaks) in cases {
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { ($0.offset + 1, String($0.element)) }
            let names = Self.packageDeclarations(lines).flatMap { Self.grdbNames(in: $0.text, grdb: grdb) }
            #expect(names.isEmpty != leaks, "\(code): \(names)")
        }
    }

    @Test func noPackageDeclarationNamesAGRDBType() throws {
        let files = try Self.files()
        let grdb = try Self.grdbTypeNames()
        #expect(grdb.contains("DatabaseQueue") && grdb.count > 100, "GRDB's type names come from the checkout (swift build fetches it)")
        let foreign = grdb.subtracting(try Self.ownTypeNames(files))
        var found: [String] = []
        for file in files where file.path.hasPrefix("Sources/PlainSQLite/") {
            for declaration in Self.packageDeclarations(file.lines) {
                let names = Self.grdbNames(in: declaration.text, grdb: foreign)
                if !names.isEmpty { found.append("\(file.path):\(declaration.number): \(names) in \(declaration.text)") }
            }
        }
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    @Test func noBridgeIsLeft() throws {
        var found: [String] = []
        for file in try Self.files() where file.path != Self.this {
            let inBackend = file.path.hasPrefix("Sources/PlainSQLite/Backend/")
            // Comment lines are dropped, so a `// BRIDGE` marker shows up only at a line's end.
            let text = try String(contentsOf: Self.root.appending(path: file.path), encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let line = String(line)
                guard ["BRIDGE", "grdb", "GRDB", "bridging", "makeWriter", "StorageWriters"].contains(where: line.contains) else { continue }
                let bridge = Self.matches(Self.bridgeAnywhere, in: line)
                    || (!inBackend && Self.matches(Self.bridgeOutsideBackend, in: line))
                if bridge { found.append("\(file.path):\(index + 1): \(line)") }
            }
        }
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }
}
