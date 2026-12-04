import Foundation
import Testing

/// The step 1 close-out grep gate (docs/research/own-sqlite-design.md, section 9, "Close-out grep
/// gate"), over the package's Swift sources:
/// - `import GRDB` and code naming `GRDB.` only in `Sources/PlainSQLite/Backend/` (the step 1
///   backend, until step 2 replaces it) and `Tests/StorageTests/Oracle/` (the GRDB oracles,
///   until step 3);
/// - no `package` declaration in PlainSQLite names a GRDB type: each declaration's full text,
///   across lines and typealiases included, comments and string literals blanked, is checked
///   against GRDB 7.12's top-level public type names (read from the checkout) and `GRDB`. The
///   only exceptions are the reviewed `collisions`, PlainSQLite's own top-level types that share a
///   GRDB name;
/// - no code resets a statement counter (`sqlite3_stmt_status` with a nonzero flag): the typed
///   binding harness uses SQLITE_STMTSTATUS_VM_STEP as execution identity (`TypedTap`);
/// - no bridge left: no `// BRIDGE` marker, `.grdb`, `Database.bridging` or `makeWriter(wrapping:`
///   outside the backend, and no `grdbWriter`, `grdbMigrator` or `StorageWriters` anywhere.
@Suite struct GRDBGateTests {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Plus the step 2 bench, which times raw GRDB against step 2 until step 3 deletes both.
    static let allowed = ["Sources/PlainSQLite/Backend/", "Tests/StorageTests/Oracle/", "Tests/PlainSQLiteTests/Bench/"]
    /// This file names what it looks for.
    static let this = "Tests/StorageTests/Contract/GRDBGateTests.swift"

    /// Every Swift file under Sources and Tests: path from the package root, and its lines with
    /// comments and string literal contents blanked (`code(_:)`), numbered.
    static func files() throws -> [(path: String, lines: [(number: Int, text: String)])] {
        var files: [(String, [(Int, String)])] = []
        for folder in ["Sources", "Tests"] {
            let base = root.appending(path: folder)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
                files.append((path, numbered(code(try String(contentsOf: url, encoding: .utf8)))))
            }
        }
        return files
    }

    static func numbered(_ text: String) -> [(number: Int, text: String)] {
        text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { ($0.offset + 1, String($0.element)) }
    }

    /// `text` with every comment and every string literal's contents replaced by spaces (newlines
    /// kept, so line numbers hold). String delimiters stay; interpolations stay code. Raw
    /// (`#"…"#`) and multiline strings and nested block comments are handled.
    static func code(_ text: String) -> String {
        let c = Array(text.unicodeScalars)
        enum Mode { case code(parens: Int), string(hashes: Int, multiline: Bool) }
        var stack: [Mode] = [.code(parens: 0)]
        var out = String.UnicodeScalarView()
        var i = 0
        func at(_ k: Int, _ s: String) -> Bool {
            var k = k
            for scalar in s.unicodeScalars {
                guard k < c.count, c[k] == scalar else { return false }
                k += 1
            }
            return true
        }
        func keep(_ n: Int) { out.append(contentsOf: c[i ..< i + n]); i += n }
        func blank(_ n: Int) { for k in i ..< i + n { out.append(c[k] == "\n" ? "\n" : " ") }; i += n }
        while i < c.count {
            switch stack[stack.count - 1] {
            case .code(let parens):
                if at(i, "//") {
                    var n = 0
                    while i + n < c.count, c[i + n] != "\n" { n += 1 }
                    blank(n)
                    continue
                }
                if at(i, "/*") {
                    var depth = 0
                    repeat {
                        if at(i, "/*") { depth += 1; blank(2) } else if at(i, "*/") { depth -= 1; blank(2) } else { blank(1) }
                    } while depth > 0 && i < c.count
                    continue
                }
                var j = i
                while j < c.count, c[j] == "#" { j += 1 }
                if j < c.count, c[j] == "\"" {
                    let multiline = at(j, "\"\"\"")
                    stack.append(.string(hashes: j - i, multiline: multiline))
                    keep(j - i + (multiline ? 3 : 1))
                    continue
                }
                if stack.count > 1, c[i] == "(" { stack[stack.count - 1] = .code(parens: parens + 1) }
                if stack.count > 1, c[i] == ")" {
                    // The end of an interpolation: back into its string.
                    if parens == 0 { stack.removeLast(); keep(1); continue }
                    stack[stack.count - 1] = .code(parens: parens - 1)
                }
                keep(1)
            case .string(let hashes, let multiline):
                let pad = String(repeating: "#", count: hashes)
                let close = (multiline ? "\"\"\"" : "\"") + pad
                if at(i, close) { stack.removeLast(); keep(close.unicodeScalars.count); continue }
                let escape = "\\" + pad
                if at(i, escape) {
                    let after = i + escape.unicodeScalars.count
                    if after < c.count, c[after] == "(" {
                        keep(escape.unicodeScalars.count + 1)
                        stack.append(.code(parens: 0))
                    } else {
                        blank(min(escape.unicodeScalars.count + 1, c.count - i))
                    }
                    continue
                }
                blank(1)
            }
        }
        return String(out)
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
        // Comments and string literals are not code.
        let source = #"""
            let a = "DatabaseQueue" // DatabaseQueue
            /* DatabaseQueue /* nested */ DatabaseQueue */ let b = #"Database"Queue"#
            let c = """
                DatabaseQueue \(f("DatabaseQueue", DatabasePool.self)) "x"
                """
            let d = "a\"DatabaseQueue\"" + DatabaseWriter
            """#
        let code = Self.code(source)
        #expect(!code.contains("DatabaseQueue") && code.contains("DatabasePool.self") && code.contains("+ DatabaseWriter"), "\(code)")
        #expect(code.split(separator: "\n", omittingEmptySubsequences: false).count == source.split(separator: "\n", omittingEmptySubsequences: false).count)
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

    /// GRDB 7.12's top-level public and open type names, from the checkout SwiftPM resolved.
    /// Top-level declarations start at the line's first column; nested ones (`Element`,
    /// `Database.TraceEvent`) can only be named through their parent.
    static func grdbTypeNames() throws -> Set<String> {
        let checkout = root.appending(path: ".build/checkouts/GRDB.swift/GRDB")
        guard let walker = FileManager.default.enumerator(at: checkout, includingPropertiesForKeys: nil) else { return [] }
        var names: Set<String> = []
        let pattern = try NSRegularExpression(
            pattern: #"^(@[A-Za-z_]+(\([^)]*\))? +)*(public|open) +((final|indirect) +)*(class|struct|enum|protocol|actor|typealias) +([A-Za-z_][A-Za-z0-9_]*)"#,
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

    /// PlainSQLite's own top-level types that share a GRDB name, reviewed at close-out X. In a
    /// PlainSQLite signature these names are PlainSQLite's (a module's own top-level types shadow
    /// an import's). `theCollisionsAreReviewed` fails when the set drifts, so a new collision is a
    /// reviewed change. A name declared anywhere else (nested, local, generic) is no exception.
    static let collisions: Set<String> = [
        "Database", "DatabaseError", "DatabaseFunction", "DatabasePool", "DatabaseValue",
        "DatabaseValueConvertible", "DatabaseWriter", "Row", "RowCursor", "Statement", "StatementArguments",
    ]

    /// The top-level type names PlainSQLite declares.
    static func ownTopLevelTypeNames(_ files: [(path: String, lines: [(number: Int, text: String)])]) throws -> Set<String> {
        let pattern = try NSRegularExpression(
            pattern: #"^(@[A-Za-z_]+(\([^)]*\))? +)*((package|public|internal|final|indirect) +)*(class|struct|enum|protocol|actor|typealias) +([A-Za-z_][A-Za-z0-9_]*)"#)
        var names: Set<String> = []
        for file in files where file.path.hasPrefix("Sources/PlainSQLite/") {
            for line in file.lines {
                guard let match = pattern.firstMatch(in: line.text, range: NSRange(line.text.startIndex..., in: line.text)) else { continue }
                names.insert(String(line.text[Range(match.range(at: 6), in: line.text)!]))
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
                let line = lines[next].text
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

    /// The GRDB names `source`'s `package` declarations mention, collisions aside.
    static func leaks(in source: String, grdb: Set<String>) -> [String] {
        let foreign = grdb.subtracting(collisions)
        return packageDeclarations(numbered(code(source))).flatMap { grdbNames(in: $0.text, grdb: foreign) }
    }

    @Test func packageDeclarationsAreReadWhole() throws {
        let grdb: Set<String> = ["DatabaseQueue", "Configuration", "ValueObservation", "Database", "Row"]
        let cases: [(String, Bool)] = [
            ("package typealias LeakedQueue = DatabaseQueue", true),
            ("package typealias LeakedQueue =\n    DatabaseQueue", true),
            ("package func open(\n    path: String,\n    configuration: Configuration\n) throws -> Int {\n    0\n}", true),
            ("package func open(path: String)\n    -> DatabaseQueue {\n}", true),
            ("package static var shared: GRDB.Database { fatalError() }", true),
            ("@inlinable package init(queue: some Sendable & ValueObservation<Int>) {}", true),
            // A name declared nested or locally hides nothing.
            ("struct Holder {\n    typealias DatabaseQueue = Int\n}\npackage func open() -> DatabaseQueue { fatalError() }", true),
            ("package func open<DatabaseQueue>(_ queue: DatabaseQueue) {}", true),
            ("package let queue = DatabaseQueue()", true),
            ("package final class DatabasePool: DatabaseWriter {\n    let queue: DatabaseQueue\n}", false),
            ("package func read(_ body: (Database) throws -> Int) rethrows -> Int {\n    let q: DatabaseQueue? = nil\n}", false),
            ("package func row(_ db: Database) -> Row? { nil }", false),
            ("init(grdb: GRDB.Database) {}", false),
            // String literals and comments are not API.
            ("package let diagnostic = \"DatabaseQueue\"", false),
            ("package let message = #\"no \"DatabaseQueue\" here\"#", false),
            ("package func f() -> Int { 0 } // DatabaseQueue", false),
            ("package func f(\n    /* DatabaseQueue */ a: Int\n) {}", false),
        ]
        for (source, leaks) in cases {
            let names = Self.leaks(in: source, grdb: grdb)
            #expect(names.isEmpty != leaks, "\(source): \(names)")
        }
    }

    @Test func theCollisionsAreReviewed() throws {
        let grdb = try Self.grdbTypeNames()
        let own = try Self.ownTopLevelTypeNames(try Self.files())
        #expect(own.contains("Database") && own.contains("Statement"), "found PlainSQLite's types")
        #expect(grdb.intersection(own) == Self.collisions, "review: \(grdb.intersection(own).symmetricDifference(Self.collisions).sorted())")
    }

    @Test func noPackageDeclarationNamesAGRDBType() throws {
        let files = try Self.files()
        let grdb = try Self.grdbTypeNames()
        #expect(grdb.contains("DatabaseQueue") && grdb.count > 100, "GRDB's type names come from the checkout (swift build fetches it)")
        let foreign = grdb.subtracting(Self.collisions)
        var found: [String] = []
        for file in files where file.path.hasPrefix("Sources/PlainSQLite/") {
            for declaration in Self.packageDeclarations(file.lines) {
                let names = Self.grdbNames(in: declaration.text, grdb: foreign)
                if !names.isEmpty { found.append("\(file.path):\(declaration.number): \(names) in \(declaration.text)") }
            }
        }
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    /// The third argument of every `sqlite3_stmt_status(` call in `lines`, as written.
    static func statusResetFlags(_ lines: [(number: Int, text: String)]) -> [(number: Int, flag: String)] {
        var found: [(Int, String)] = []
        for (index, line) in lines.enumerated() {
            var rest = Substring(line.text)
            while let start = rest.range(of: "sqlite3_stmt_status") {
                // Comments are already blanked, so only whitespace may sit between the name and its
                // `(`. Anything else (a reference, a longer identifier) counts as an unknown flag.
                let after = rest[start.upperBound...] + lines[(index + 1)...].map { "\n" + $0.text }.joined()
                guard let open = after.firstIndex(where: { !$0.isWhitespace }), after[open] == "(" else {
                    if let next = after.first, next.isLetter || next.isNumber || next == "_" {
                        rest = rest[start.upperBound...]
                        continue
                    }
                    found.append((line.number, "?"))
                    rest = rest[start.upperBound...]
                    continue
                }
                // The call's arguments, across lines, to its closing parenthesis.
                let source = after[after.index(after: open)...]
                var depth = 1
                var arguments = [""]
                for character in source {
                    if character == "(" { depth += 1 }
                    if character == ")" { depth -= 1; if depth == 0 { break } }
                    if character == "," && depth == 1 { arguments.append(""); continue }
                    arguments[arguments.count - 1].append(character)
                }
                found.append((line.number, arguments.count == 3 ? arguments[2].trimmingCharacters(in: .whitespacesAndNewlines) : "?"))
                rest = rest[start.upperBound...]
            }
        }
        return found
    }

    /// `TypedTap` joins tap and trace by SQLITE_STMTSTATUS_VM_STEP, which only a nonzero reset flag
    /// clears; no code may pass one. Covers Sources, Tests, and GRDB's sources (step 1 runs them).
    @Test func noCodeResetsAStatementCounter() throws {
        let fixture = Self.statusResetFlags(Self.numbered(Self.code("""
            let a = sqlite3_stmt_status(s, SQLITE_STMTSTATUS_VM_STEP, 0)
            let b = sqlite3_stmt_status(
                f(s, 2), SQLITE_STMTSTATUS_RUN,
                1)
            let c = "sqlite3_stmt_status(s, 0, 1)"
            let d = sqlite3_stmt_status /* reset */ (s, SQLITE_STMTSTATUS_VM_STEP, 1)
            let e = sqlite3_stmt_status
            let f = sqlite3_stmt_status_reset_everything()
            """)))
        #expect(fixture.map(\.flag) == ["0", "1", "1", "?"])
        var files = try Self.files()
        let checkout = Self.root.appending(path: ".build/checkouts/GRDB.swift/GRDB")
        let walker = FileManager.default.enumerator(at: checkout, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            files.append(("GRDB/" + url.lastPathComponent, Self.numbered(Self.code(try String(contentsOf: url, encoding: .utf8)))))
        }
        var calls = 0
        var found: [String] = []
        for file in files where file.path != Self.this {
            for call in Self.statusResetFlags(file.lines) {
                calls += 1
                if call.flag != "0" { found.append("\(file.path):\(call.number): reset flag \(call.flag)") }
            }
        }
        #expect(calls >= 3, "found the calls")
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    @Test func noBridgeIsLeft() throws {
        var found: [String] = []
        for file in try Self.files() where file.path != Self.this {
            // PlainSQLiteTests pick a backend by `BackendKind` (`.grdb` is the step 1 oracle that
            // step 2 is compared with), which is no bridge.
            let inBackend = file.path.hasPrefix("Sources/PlainSQLite/Backend/") || file.path.hasPrefix("Tests/PlainSQLiteTests/")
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
