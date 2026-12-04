import Foundation
import Testing

/// The step 1 close-out grep gate (docs/research/own-sqlite-design.md, section 9, "Close-out grep
/// gate"), over the package's Swift sources:
/// - `import GRDB` and code naming `GRDB.` only in `Sources/PlainSQLite/Backend/` (the step 1
///   backend, until step 2 replaces it) and `Tests/StorageTests/Oracle/` (the GRDB oracles,
///   until step 3);
/// - no `package` declaration in PlainSQLite names a GRDB type;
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

    static let grdbUse = #"^\s*(@testable\s+)?import\s+GRDB\b|\bGRDB\.[A-Za-z]"#
    static let bridgeAnywhere = #"//\s*BRIDGE\b|\bgrdbWriter\b|\bgrdbMigrator\b|\bStorageWriters\b|\bregisterGRDB\b"#
    static let bridgeOutsideBackend = #"\.grdb\b|\bbridging\(|makeWriter\(wrapping"#

    @Test func patternsCatchWhatTheyAreFor() {
        #expect(Self.matches(Self.grdbUse, in: "import GRDB") && Self.matches(Self.grdbUse, in: "@testable import GRDB"))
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

    @Test func noPackageDeclarationNamesAGRDBType() throws {
        let found = try Self.files().filter { $0.path.hasPrefix("Sources/PlainSQLite/") }.flatMap { file in
            file.lines.filter { $0.text.contains("GRDB") && Self.matches(#"^\s*package\b.*\bGRDB\b"#, in: $0.text) }.map { "\(file.path):\($0.number)" }
        }
        #expect(found.isEmpty, "\(found)")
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
