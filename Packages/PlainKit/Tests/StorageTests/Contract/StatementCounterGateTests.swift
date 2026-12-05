import Foundation
import Testing

/// No code resets a statement counter: `sqlite3_stmt_status` with a nonzero reset flag. The typed
/// binding harness uses SQLITE_STMTSTATUS_VM_STEP as execution identity (`TypedTap`), and only a
/// nonzero reset flag clears it. The scan covers the package's Swift sources, Sources and Tests,
/// with comments and string literals blanked.
@Suite struct StatementCounterGateTests {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// This file names what it looks for.
    static let this = "Tests/StorageTests/Contract/StatementCounterGateTests.swift"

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
    /// clears; no code may pass one.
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
        var calls = 0
        var found: [String] = []
        for file in try Self.files() where file.path != Self.this {
            for call in Self.statusResetFlags(file.lines) {
                calls += 1
                if call.flag != "0" { found.append("\(file.path):\(call.number): reset flag \(call.flag)") }
            }
        }
        #expect(calls >= 2, "found the calls")
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }
}
