import Foundation

/// Maps what differs from run to run to placeholders, the same way in `sql`, `expanded`, decoded
/// arguments, dumps and results, so relations between them hold (docs/research/grdb-removal.md,
/// "Scenario transcripts"):
/// - UUIDs the code makes (record names, history delete ids, the device id) become `<uuid:N>`, in
///   order of first appearance (`<uuid:N:lc>` when stored lowercase). Scenario UUIDs start with
///   `00000000-0000-` and stay as they are.
/// - Timestamps inside the run's window, SQLite-clock (`strftime('now')`) or Swift-clock
///   (`Date()` in `History.swift` and `HistoryRecorder`), become `<now>`. Scenario dates stay
///   far from the window. One placeholder for all: two clock reads in the same millisecond or
///   not is not stable, so order between them is asserted by behavior tests, not here.
/// - JSON text is re-serialized with sorted keys (it compares semantically).
final class Normalizer {
    private var uuids: [String: Int] = [:]
    let window: ClosedRange<Date>

    init(window: ClosedRange<Date>) {
        self.window = window
    }

    private static let uuidPattern = try! NSRegularExpression(
        pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")
    private static let timePattern = try! NSRegularExpression(
        pattern: "[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?")

    /// JSON text re-serialized with sorted keys; anything else unchanged. Stateless, so dumps use
    /// it before deciding whether a table changed (Foundation's `JSONEncoder` key order varies).
    static func canonicalJSON(_ text: String) -> String {
        guard let first = text.first, first == "{" || first == "[",
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        else { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// A blob's hex, normalized as text when its bytes are UTF-8 (sync state, device ids).
    func blobHex(_ hex: String) -> String {
        let bytes = Exact.bytes(hex: hex)
        guard !bytes.isEmpty, let decoded = String(validating: bytes, as: UTF8.self) else { return hex }
        let normalized = text(decoded)
        return normalized == decoded ? hex : Exact.hex(normalized.utf8)
    }

    func text(_ input: String) -> String {
        var text = Self.canonicalJSON(input)
        text = replace(Self.uuidPattern, in: text) { match in
            if match.uppercased().hasPrefix("00000000-0000-") { return match }
            let key = match.lowercased()
            let number = uuids[key] ?? {
                let next = uuids.count + 1
                uuids[key] = next
                return next
            }()
            return match == match.lowercased() && match != match.uppercased() ? "<uuid:\(number):lc>" : "<uuid:\(number)>"
        }
        text = replace(Self.timePattern, in: text) { match in
            guard let date = Self.parse(match), window.contains(date) else { return match }
            return "<now>"
        }
        return text
    }

    /// A tagged cell or result leaf (`Exact`, `Reflect`).
    func cell(_ cell: String) -> String {
        guard let colon = cell.firstIndex(of: ":") else { return cell }
        let tag = cell[..<colon], rest = cell[cell.index(after: colon)...]
        switch tag {
        case "text", "url":
            let bytes = Exact.bytes(hex: rest)
            guard let decoded = String(validating: bytes, as: UTF8.self) else { return cell }
            let normalized = text(decoded)
            return normalized == decoded ? cell : "\(tag):" + Exact.hex(normalized.utf8)
        case "blob":
            // JSON blobs (other devices' tabs, sync state) compare semantically too.
            return "blob:" + blobHex(String(rest))
        case "date":
            return window.contains(Date(timeIntervalSince1970: Exact.double(bits: rest))) ? "date:<now>" : cell
        case "uuid":
            return "uuid:" + text(String(rest))
        default:
            return cell
        }
    }

    func json(_ value: JSONValue) -> JSONValue {
        value.mapStrings(cell)
    }

    /// A tapped binding: TEXT through `text` (UUIDs and clock times), BLOB through `blobHex`;
    /// numbers stay exact.
    func typed(_ value: TypedValue) -> TypedValue {
        switch value {
        case .text(let hex):
            let bytes = Exact.bytes(hex: hex)
            guard let decoded = String(validating: bytes, as: UTF8.self) else { return value }
            return .text(hexUTF8: Exact.hex(Array(text(decoded).utf8)))
        case .blob(let hex): return .blob(hex: blobHex(hex))
        default: return value
        }
    }

    func value(_ value: CapturedValue) -> CapturedValue {
        switch value {
        case .text(let v): .text(text(v))
        case .blob(let v): .blob(blobHex(v))
        default: value
        }
    }

    /// SQL text with its string literals normalized; everything else byte for byte.
    func sql(_ sql: String) -> String {
        SQLLexer.tokens(sql).map { token in
            if token.kind == .blob {
                let hex = String(token.text.dropFirst(2).dropLast())
                let normalized = blobHex(hex)
                return normalized == hex ? token.text : "x'" + normalized + "'"
            }
            guard token.kind == .string else { return token.text }
            let content = SQLLexer.unquote(token.text)
            let normalized = text(content)
            return normalized == content ? token.text : SQLLexer.quote(normalized)
        }.joined()
    }

    private func replace(_ pattern: NSRegularExpression, in text: String, _ transform: (String) -> String) -> String {
        let ns = text as NSString
        var out = ""
        var last = 0
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            out += transform(ns.substring(with: match.range))
            last = match.range.location + match.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    static func parse(_ text: String) -> Date? {
        let digits = text.split(whereSeparator: { !$0.isNumber }).map(String.init)
        guard digits.count >= 6 else { return nil }
        var components = DateComponents()
        components.year = Int(digits[0])
        components.month = Int(digits[1])
        components.day = Int(digits[2])
        components.hour = Int(digits[3])
        components.minute = Int(digits[4])
        components.second = Int(digits[5])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: components) else { return nil }
        let fraction = digits.count > 6 ? Double("0." + digits[6]) ?? 0 : 0
        return date.addingTimeInterval(fraction)
    }
}
