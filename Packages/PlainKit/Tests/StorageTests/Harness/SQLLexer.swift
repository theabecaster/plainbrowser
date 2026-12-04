import Foundation

/// A small SQLite lexer: enough to line up a statement's parameters with the literals SQLite's
/// `sqlite3_expanded_sql` put in their place, and to fold whitespace so the two backends' texts
/// compare (docs/research/own-sqlite-design.md, section 8, "Arguments").
struct SQLToken: Equatable {
    enum Kind: Equatable { case space, comment, string, blob, identifier, number, parameter, symbol }
    var kind: Kind
    var text: String
}

struct SQLLexerError: Error, CustomStringConvertible {
    var description: String
}

enum SQLLexer {
    static func tokens(_ sql: String) -> [SQLToken] {
        let s = Array(sql.unicodeScalars)
        var tokens: [SQLToken] = []
        var i = 0
        func text(_ from: Int, _ to: Int) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: s[from ..< to])
            return String(view)
        }
        func isIdentStart(_ c: Unicode.Scalar) -> Bool {
            c == "_" || (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122) || c.value > 127
        }
        func isIdent(_ c: Unicode.Scalar) -> Bool {
            isIdentStart(c) || (c.value >= 48 && c.value <= 57) || c == "$"
        }
        func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 48 && c.value <= 57 }
        func quoted(_ start: Int, close: Unicode.Scalar) -> Int {
            // Returns the index after the closing quote; a doubled quote is an escaped one.
            var j = start + 1
            while j < s.count {
                if s[j] == close {
                    if close != "]", j + 1 < s.count, s[j + 1] == close { j += 2; continue }
                    return j + 1
                }
                j += 1
            }
            return s.count
        }
        while i < s.count {
            let c = s[i]
            let start = i
            if c == " " || c == "\n" || c == "\t" || c == "\r" || c == "\u{0C}" {
                while i < s.count, [" ", "\n", "\t", "\r", "\u{0C}"].contains(s[i]) { i += 1 }
                tokens.append(SQLToken(kind: .space, text: text(start, i)))
            } else if c == "-", i + 1 < s.count, s[i + 1] == "-" {
                while i < s.count, s[i] != "\n" { i += 1 }
                tokens.append(SQLToken(kind: .comment, text: text(start, i)))
            } else if c == "/", i + 1 < s.count, s[i + 1] == "*" {
                i += 2
                while i < s.count, !(s[i] == "*" && i + 1 < s.count && s[i + 1] == "/") { i += 1 }
                i = min(s.count, i + 2)
                tokens.append(SQLToken(kind: .comment, text: text(start, i)))
            } else if (c == "x" || c == "X"), i + 1 < s.count, s[i + 1] == "'" {
                i = quoted(i + 1, close: "'")
                tokens.append(SQLToken(kind: .blob, text: text(start, i)))
            } else if c == "'" {
                i = quoted(i, close: "'")
                tokens.append(SQLToken(kind: .string, text: text(start, i)))
            } else if c == "\"" || c == "`" {
                i = quoted(i, close: c)
                tokens.append(SQLToken(kind: .identifier, text: text(start, i)))
            } else if c == "[" {
                i = quoted(i, close: "]")
                tokens.append(SQLToken(kind: .identifier, text: text(start, i)))
            } else if c == "?" {
                i += 1
                while i < s.count, isDigit(s[i]) { i += 1 }
                tokens.append(SQLToken(kind: .parameter, text: text(start, i)))
            } else if (c == ":" || c == "@" || c == "$"), i + 1 < s.count, isIdent(s[i + 1]) {
                i += 1
                while i < s.count, isIdent(s[i]) { i += 1 }
                tokens.append(SQLToken(kind: .parameter, text: text(start, i)))
            } else if isDigit(c) || (c == "." && i + 1 < s.count && isDigit(s[i + 1])) {
                if c == "0", i + 1 < s.count, s[i + 1] == "x" || s[i + 1] == "X" {
                    i += 2
                    while i < s.count, s[i].properties.isASCIIHexDigit { i += 1 }
                } else {
                    while i < s.count, isDigit(s[i]) || s[i] == "." { i += 1 }
                    if i < s.count, s[i] == "e" || s[i] == "E" {
                        i += 1
                        if i < s.count, s[i] == "+" || s[i] == "-" { i += 1 }
                        while i < s.count, isDigit(s[i]) { i += 1 }
                    }
                }
                tokens.append(SQLToken(kind: .number, text: text(start, i)))
            } else if isIdentStart(c) {
                while i < s.count, isIdent(s[i]) { i += 1 }
                tokens.append(SQLToken(kind: .identifier, text: text(start, i)))
            } else {
                let two = i + 1 < s.count ? text(i, i + 2) : ""
                let three = i + 2 < s.count ? text(i, i + 3) : ""
                if three == "->>" {
                    i += 3
                } else if ["<=", ">=", "!=", "<>", "==", "||", "<<", ">>", "->"].contains(two) {
                    i += 2
                } else {
                    i += 1
                }
                tokens.append(SQLToken(kind: .symbol, text: text(start, i)))
            }
        }
        return tokens
    }

    /// `sql` with every run of whitespace outside literals folded to one space and the ends
    /// trimmed. String literals are passed through `literal` (the normalizer's hook).
    static func canonical(_ sql: String, literal: (SQLToken) -> String = { $0.text }) -> String {
        var out = ""
        var pendingSpace = false
        for token in tokens(sql) {
            if token.kind == .space {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace { out += " " }
            pendingSpace = false
            out += token.kind == .string || token.kind == .blob ? literal(token) : token.text
        }
        return out
    }

    /// The value of each parameter, by index (1-based in SQLite; element 0 here is parameter 1),
    /// recovered by lining up `sql`'s parameter tokens with `expanded`'s literals.
    static func arguments(sql: String, expanded: String) throws -> [CapturedValue] {
        let a = tokens(sql).filter { $0.kind != .space }
        let b = tokens(expanded).filter { $0.kind != .space }
        var values: [Int: CapturedValue] = [:]
        var names: [String: Int] = [:]
        var next = 1
        var j = 0
        for token in a {
            guard token.kind == .parameter else {
                guard j < b.count, b[j] == token || (token.kind == .comment && b[j].kind == .comment) else {
                    throw SQLLexerError(description: "token mismatch at \(token.text) in \(sql) / \(expanded)")
                }
                j += 1
                continue
            }
            let index: Int
            if token.text == "?" {
                index = next
            } else if token.text.hasPrefix("?") {
                index = Int(token.text.dropFirst())!
            } else if let known = names[token.text] {
                index = known
            } else {
                index = next
                names[token.text] = index
            }
            next = max(next, index + 1)
            guard j < b.count else { throw SQLLexerError(description: "missing literal for \(token.text) in \(expanded)") }
            let (value, used) = try literal(b, at: j)
            j += used
            if let old = values[index], old != value {
                throw SQLLexerError(description: "parameter \(token.text) expanded to \(old) and \(value)")
            }
            values[index] = value
        }
        guard j == b.count else { throw SQLLexerError(description: "trailing tokens in \(expanded)") }
        guard !values.isEmpty else { return [] }
        return (1 ... values.keys.max()!).map { values[$0] ?? .null }
    }

    static func literal(_ tokens: [SQLToken], at j: Int) throws -> (CapturedValue, Int) {
        let token = tokens[j]
        switch token.kind {
        case .string:
            return (.text(unquote(token.text)), 1)
        case .blob:
            let hex = String(token.text.dropFirst(2).dropLast())
            return (.blob(hex.lowercased()), 1)
        case .number:
            return (number(token.text), 1)
        case .identifier where token.text.uppercased() == "NULL":
            return (.null, 1)
        case .identifier where ["INF", "NAN"].contains(token.text.uppercased()):
            return (.real(token.text), 1)
        case .symbol where token.text == "-" && j + 1 < tokens.count && tokens[j + 1].kind == .number
            && Int64("-" + tokens[j + 1].text) != nil:
            return (.integer(Int64("-" + tokens[j + 1].text)!), 2)
        case .symbol where token.text == "-" && j + 1 < tokens.count:
            let (value, used) = try literal(tokens, at: j + 1)
            switch value {
            case .integer(let v): return (.integer(-v), used + 1)
            case .real(let text): return (.real("-" + text), used + 1)
            default: throw SQLLexerError(description: "unexpected negative literal \(value)")
            }
        default:
            throw SQLLexerError(description: "not a literal: \(token.text)")
        }
    }

    private static func number(_ text: String) -> CapturedValue {
        if !text.contains("."), !text.contains("e"), !text.contains("E"), let value = Int64(text) {
            return .integer(value)
        }
        return .real(text)
    }

    static func unquote(_ literal: String) -> String {
        String(literal.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }
}
