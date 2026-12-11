import Foundation

/// One bound value as the capture recovers it from SQLite's expanded SQL. Stored as one short
/// string (`null`, `int:5`, `real:1.5`, `text:abc`, `blob:00ff`) so goldens stay readable.
enum CapturedValue: Codable, Equatable, Hashable, CustomStringConvertible {
    case null
    case integer(Int64)
    /// SQLite's 15-significant-digit text (`%!.15g`): compared as text.
    case real(String)
    case text(String)
    /// Lowercase hex.
    case blob(String)

    var description: String {
        switch self {
        case .null: "null"
        case .integer(let v): "int:\(v)"
        case .real(let v): "real:\(v)"
        case .text(let v): "text:\(v)"
        case .blob(let v): "blob:\(v)"
        }
    }

    init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        if text == "null" { self = .null; return }
        guard let colon = text.firstIndex(of: ":") else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: text)) }
        let tag = text[..<colon], rest = String(text[text.index(after: colon)...])
        switch tag {
        case "int": self = .integer(Int64(rest)!)
        case "real": self = .real(rest)
        case "text": self = .text(rest)
        case "blob": self = .blob(rest)
        default: throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: text))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

struct CapturedStatement: Codable, Equatable, Sendable {
    /// Order inside the step, kept (re-numbered after sorting in an unordered step).
    var index: Int
    /// What the gate does with it (`SQLGate`): application SQL and trigger markers compare
    /// exactly; transaction statements by kind and position; read wrappers by the allowance.
    var kind: StatementKind
    /// `sqlite3_sql`, after the normalizer (literals only; whitespace kept).
    var sql: String
    /// `sqlite3_expanded_sql` byte for byte, after the same normalizer.
    var expanded: String
    var parameterNames: [String?]
    var readonly: Bool
    /// Decoded from `expanded` by `SQLLexer`; supplementary only (REAL is 15 digits, TEXT is cut
    /// at a NUL). Lossless witnesses are the dumps and results.
    var decodedArguments: [CapturedValue]
    /// From `PlainSQLite`'s binding tap, from step 1 on; nil in S0 goldens.
    var typedArguments: [TypedValue]?
}

enum StatementKind: String, Codable, Equatable {
    case application
    /// `-- TRIGGER name`: a schema trigger's program started.
    case trigger
    /// `-- <sql>`: one statement of that trigger program (schema SQL, compared exactly).
    case triggerStatement
    /// BEGIN, COMMIT, ROLLBACK, SAVEPOINT, RELEASE.
    case transaction
    /// `PRAGMA query_only = 1/0` around a read (`Goldens/wrapper-allowance.json`).
    case readWrapper
}

/// A binding as `PlainSQLite`'s tap records it (lossless). Unused in S0.
enum TypedValue: Codable, Equatable {
    case null, integer(Int64), realBits(UInt64), text(hexUTF8: String), blob(hex: String)
}

/// A table's rows after a step. Each cell is its storage class and exact value, as one string:
/// `null`, `integer:5`, `real:<hex of Double.bitPattern>`, `text:<hex of UTF-8 bytes>`,
/// `blob:<hex>`. Rows are sorted, so row order never depends on insert order; order that matters
/// is in the columns (`position`, `rowID`, `revision`).
struct TableDump: Codable, Equatable, Sendable {
    var columns: [String]
    var rows: [[String]]
}

struct Transcript: Codable, Equatable, Sendable {
    var scenario: String
    var steps: [Step]

    struct Step: Codable, Equatable, Sendable {
        var call: String
        /// False where the code's own statement order comes from Dictionary or Set iteration
        /// (tab session writes, the blocking allow list, tracker rows): statements are then
        /// compared as a sorted list.
        var ordered: Bool
        var result: JSONValue
        var statements: [CapturedStatement]
        /// Only the tables whose rows changed in this step, each in full.
        var dumps: [String: TableDump]
    }
}

/// A JSON value with a stable encoding: objects with sorted keys, doubles as text so the exact
/// value round trips.
indirect enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    /// Swift's shortest round-trip text.
    case double(String)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let v = try? container.decode(Bool.self) { self = .bool(v); return }
        if let v = try? container.decode(Int64.self) { self = .int(v); return }
        if let v = try? container.decode(String.self) {
            self = v.hasPrefix("double:") ? .double(String(v.dropFirst(7))) : .string(v)
            return
        }
        if let v = try? container.decode([JSONValue].self) { self = .array(v); return }
        self = .object(try container.decode([String: JSONValue].self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode("double:" + v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }

    func mapStrings(_ transform: (String) -> String) -> JSONValue {
        switch self {
        case .string(let v): .string(transform(v))
        case .array(let v): .array(v.map { $0.mapStrings(transform) })
        case .object(let v): .object(v.mapValues { $0.mapStrings(transform) })
        default: self
        }
    }

    var sortKey: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
    }
}

/// The exact encodings shared by dumps and results (design revision 3): REAL as the hex of
/// `Double.bitPattern`, TEXT as the hex of its UTF-8 bytes, BLOB as hex, INTEGER as decimal.
enum Exact {
    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func bytes(hex: some StringProtocol) -> [UInt8] {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index ..< next], radix: 16)!)
            index = next
        }
        return out
    }

    static func bits(_ value: Double) -> String {
        let text = String(value.bitPattern, radix: 16)
        return String(repeating: "0", count: 16 - text.count) + text
    }

    static func double(bits: some StringProtocol) -> Double {
        Double(bitPattern: UInt64(bits, radix: 16)!)
    }

    static func cell(_ cell: RawCell) -> String {
        switch cell {
        case .null: "null"
        case .integer(let v): "integer:\(v)"
        case .real(let v): "real:" + bits(v)
        case .text(let v): "text:" + hex(v)
        case .blob(let v): "blob:" + hex(v)
        }
    }
}

/// Turns any return value into JSON by reflection: structs and tuples as objects, enums by case,
/// Sets sorted, Dictionaries by key. Leaves use the exact encodings (`Exact`): `text:`, `url:`
/// (UTF-8 hex), `real:` and `date:` (bits of the value or of its seconds since 1970), `blob:`,
/// `uuid:`.
enum Reflect {
    static func json(_ value: Any) -> JSONValue {
        switch value {
        case let v as JSONValue: return v
        case let v as Bool where type(of: value) == Bool.self: return .bool(v)
        case let v as Int: return .int(Int64(v))
        case let v as Int64: return .int(v)
        case let v as Int32: return .int(Int64(v))
        case let v as UInt8: return .int(Int64(v))
        case let v as Double: return .string("real:" + Exact.bits(v))
        case let v as String: return .string("text:" + Exact.hex(v.utf8))
        case let v as Substring: return .string("text:" + Exact.hex(v.utf8))
        case let v as URL: return .string("url:" + Exact.hex(v.absoluteString.utf8))
        case let v as UUID: return .string("uuid:" + v.uuidString)
        case let v as Date: return .string("date:" + Exact.bits(v.timeIntervalSince1970))
        case let v as Data: return .string("blob:" + Exact.hex(v))
        case let v as any Error: return .object(["error": .string(String(describing: type(of: v)))])
        default: break
        }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional:
            guard let child = mirror.children.first else { return .null }
            return json(child.value)
        case .collection:
            return .array(mirror.children.map { json($0.value) })
        case .set:
            return .array(mirror.children.map { json($0.value) }.sorted { $0.sortKey < $1.sortKey })
        case .dictionary:
            var object: [String: JSONValue] = [:]
            for child in mirror.children {
                let pair = Mirror(reflecting: child.value).children.map(\.value)
                let key: String = switch json(pair[0]) {
                case .string(let s): s
                case let other: other.sortKey
                }
                object[key] = json(pair[1])
            }
            return .object(object)
        case .enum:
            guard let child = mirror.children.first else { return .string("case:\(value)") }
            return .object([child.label ?? "case": json(child.value)])
        case .struct, .class, .tuple:
            var object: [String: JSONValue] = [:]
            for (index, child) in mirror.children.enumerated() {
                var label = child.label ?? ".\(index)"
                if label.hasPrefix(".") { label = "_\(label.dropFirst())" }
                object[label] = json(child.value)
            }
            return .object(object)
        default:
            return .string("case:\(value)")
        }
    }
}
