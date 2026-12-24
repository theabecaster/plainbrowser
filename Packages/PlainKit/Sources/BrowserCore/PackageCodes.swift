import Foundation

// Package tracking codes (docs/research/tracking-codes.md §2, §3, §7.1): Plain's own rules, ported
// from the MIT-licensed `jkeen/tracking_number_data` (patterns and checksums; notice in
// docs/decisions.md, "Tracking codes"). Pure and synchronous: the messages measurer runs it off
// the main thread beside links and mentions, and `swift test` checks it on macOS.

/// A carrier, by Plain's id: `ups`, `usps`, `fedex`, `dhl`, `amazon`, `correos`, `correosMX`,
/// `estafeta`, `canadaPost`, or `post(XX)` for another country's post (an S10 code). The same ids
/// Plain's server takes as a hint (docs/messages-api.md §16b).
public struct PackageCarrier: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let ups = PackageCarrier(rawValue: "ups")
    public static let usps = PackageCarrier(rawValue: "usps")
    public static let fedex = PackageCarrier(rawValue: "fedex")
    public static let dhl = PackageCarrier(rawValue: "dhl")
    public static let amazon = PackageCarrier(rawValue: "amazon")
    public static let correos = PackageCarrier(rawValue: "correos")
    public static let correosMX = PackageCarrier(rawValue: "correosMX")
    public static let estafeta = PackageCarrier(rawValue: "estafeta")
    public static let canadaPost = PackageCarrier(rawValue: "canadaPost")
    public static func post(_ country: String) -> PackageCarrier { PackageCarrier(rawValue: "post(\(country.uppercased()))") }

    /// A code saved by hand that none of Plain's rules know (`PackageCodes.typed`): no carrier,
    /// no page of its own. Track searches the code with the person's search engine.
    public static let other = PackageCarrier(rawValue: "other")

    /// The carrier's name as people know it (proper names: the same in every language).
    /// A carrier this build doesn't know (synced from a later one) reads as "Post" for a
    /// country's post, else its id; a code with no carrier reads "Package".
    public var name: String {
        if let entry = Self.table[rawValue] { return entry.name }
        if self == .other { return String(localized: "Package") }
        return rawValue.hasPrefix("post(") ? String(localized: "Post") : rawValue
    }

    /// The carrier's own tracking page for `key` (Plain's template, never Apple's redirect or a
    /// neutral tracker), or nil when the carrier has no address that takes the code.
    public func trackingURL(for key: String) -> URL? {
        guard let template = Self.table[rawValue]?.template, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return URL(string: template.replacingOccurrences(of: "%s", with: key))
    }

    /// The carrier's tracking page without the code, where the code is pasted (owner decision D3:
    /// the tap opens it and copies the code).
    public var trackingPage: URL? { Self.table[rawValue].flatMap { URL(string: $0.page) } }

    /// Whether Plain knows this carrier (a synced package from a later build may name one it doesn't).
    public var isKnown: Bool { Self.table[rawValue] != nil }

    struct Entry {
        let name: String
        /// `%s` stands for the code; nil when no address takes it.
        let template: String?
        let page: String
    }

    /// Templates from the repository's courier files, checked 2026-12-18 (tracking-codes §3).
    static let table: [String: Entry] = [
        "ups": Entry(name: "UPS", template: "https://www.ups.com/track?tracknum=%s", page: "https://www.ups.com/track"),
        "usps": Entry(name: "USPS", template: "https://tools.usps.com/go/TrackConfirmAction?tLabels=%s", page: "https://tools.usps.com/go/TrackConfirmAction"),
        "fedex": Entry(name: "FedEx", template: "https://www.fedex.com/fedextrack/?trknbr=%s", page: "https://www.fedex.com/fedextrack/"),
        "dhl": Entry(
            name: "DHL", template: "https://www.dhl.com/global-en/home/tracking/tracking-express.html?submit=1&tracking-id=%s",
            page: "https://www.dhl.com/global-en/home/tracking.html"
        ),
        "amazon": Entry(name: "Amazon", template: "https://track.amazon.com/tracking/%s", page: "https://track.amazon.com"),
        "correos": Entry(
            name: "Correos", template: "https://www.correos.es/es/es/herramientas/localizador/envios/detalle?tracking-number=%s",
            page: "https://www.correos.es/es/es/herramientas/localizador/envios"
        ),
        "correosMX": Entry(
            name: "Correos de México", template: nil, page: "https://www.correosdemexico.gob.mx/SSLServicios/SeguimientoEnvio/Seguimiento.aspx"
        ),
        "estafeta": Entry(name: "Estafeta", template: nil, page: "https://www.estafeta.com/rastrear-envio"),
        "canadaPost": Entry(
            name: "Canada Post", template: "https://www.canadapost-postescanada.ca/track-reperage/en#/search?searchFor=%s",
            page: "https://www.canadapost-postescanada.ca/track-reperage/en"
        ),
        "post(GB)": Entry(name: "Royal Mail", template: "https://www.royalmail.com/track-your-item#/tracking-results/%s", page: "https://www.royalmail.com/track-your-item"),
        "post(DE)": Entry(
            name: "Deutsche Post", template: "https://www.dhl.de/de/privatkunden/pakete-empfangen/verfolgen.html?piececode=%s",
            page: "https://www.dhl.de/de/privatkunden/pakete-empfangen/verfolgen.html"
        ),
        "post(FR)": Entry(name: "La Poste", template: "https://www.laposte.fr/outils/suivre-vos-envois?code=%s", page: "https://www.laposte.fr/outils/suivre-vos-envois"),
        "post(AR)": Entry(name: "Correo Argentino", template: nil, page: "https://www.correoargentino.com.ar/formularios/e-commerce"),
    ]

    /// The post an S10 code's country suffix names, when Plain has its page.
    static func s10Post(_ country: String) -> PackageCarrier? {
        switch country {
        case "US": .usps
        case "ES": .correos
        case "MX": .correosMX
        case "CA": .canadaPost
        case "GB", "DE", "FR", "AR": .post(country)
        default: nil
        }
    }

    /// Plain's carrier for the name Apple's detector gives, when it is one Plain knows.
    public static func fromApple(_ name: String) -> PackageCarrier? {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        if folded.contains("usps") || folded.contains("postal service") { return .usps }
        if folded.contains("ups") { return .ups }
        if folded.contains("fedex") { return .fedex }
        if folded.contains("dhl") { return .dhl }
        if folded.contains("amazon") { return .amazon }
        if folded.contains("estafeta") { return .estafeta }
        if folded.contains("canada") { return .canadaPost }
        if folded.contains("correos de mexico") { return .correosMX }
        if folded.contains("correos") { return .correos }
        return nil
    }
}

/// A code found in a text.
public struct PackageCode: Hashable, Sendable {
    /// Where it is, in the text's UTF-16 units (as links and mentions are).
    public var range: NSRange
    /// As written (spaces and dashes kept).
    public var written: String
    /// Uppercase, no spaces or dashes: the same package wherever it is written.
    public var key: String
    public var carrier: PackageCarrier
    /// Letters or a fixed prefix and a check: recognized anywhere. Otherwise digits only, or no
    /// check: recognized only with Apple's agreement and a cue word (§2.3).
    public var isStrong: Bool

    public init(range: NSRange, written: String, key: String, carrier: PackageCarrier, isStrong: Bool) {
        self.range = range
        self.written = written
        self.key = key
        self.carrier = carrier
        self.isStrong = isStrong
    }

    public var trackingURL: URL? { carrier.trackingURL(for: key) }

    /// The code for a row or a strip: the start and the end, the middle cut ("1Z99…4784").
    public static func shortened(_ key: String) -> String {
        guard key.count > 12 else { return key }
        return "\(key.prefix(4))…\(key.suffix(4))"
    }
}

/// What Apple's `DataDetector` said about a text (`shipmentTrackingNumber` matches), in the same
/// units: the agreement a weak code needs.
public struct PackageAppleMatch: Hashable, Sendable {
    public var range: NSRange
    public var carrier: String
    public var number: String

    public init(range: NSRange, carrier: String, number: String) {
        self.range = range
        self.carrier = carrier
        self.number = number
    }
}

public enum PackageCodes {
    /// Uppercase, spaces and dashes out.
    public static func key(_ written: String) -> String {
        String(written.unicodeScalars.filter { $0 != " " && $0 != "-" && $0 != "\u{00A0}" }).uppercased()
    }

    /// The cheap check before any rule (`packageMinimumDigits` ASCII digits in the text).
    public static func mightContain(_ text: String) -> Bool {
        var digits = 0
        for byte in text.utf8 where byte >= 48 && byte <= 57 {
            digits += 1
            if digits >= FixedChoices.packageMinimumDigits { return true }
        }
        return false
    }

    /// Whether a cue word (`FixedChoices.packageCueWords`) is in `text`, as a word.
    public static func hasCueWord(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var words = Set<Substring>()
        for word in folded.split(whereSeparator: { !$0.isLetter }) { words.insert(word) }
        return FixedChoices.packageCueWords.contains { words.contains(Substring($0)) }
    }

    /// The codes in `text`, in order, never overlapping: strong forms always; weak forms only when
    /// `apple` holds a match on the same code and a cue word is in `text`. Codes inside `excluded`
    /// ranges (the text's web links) are left to the link.
    public static func recognize(_ text: String, apple: [PackageAppleMatch] = [], excluding excluded: [NSRange] = []) -> [PackageCode] {
        guard mightContain(text) else { return [] }
        let all = candidates(text, excluding: excluded)
        guard all.contains(where: { !$0.isStrong }) else { return all }
        let cue = hasCueWord(text)
        return all.compactMap { code in
            if code.isStrong { return code }
            // Apple's match is this code: the same number, where this code is written.
            guard cue, let match = apple.first(where: { key($0.number) == code.key && NSIntersectionRange($0.range, code.range).length == code.range.length })
            else { return nil }
            var agreed = code
            // A digits-only code that fits two carriers (DHL's 10, FedEx's 12): Apple's carrier
            // decides when it is one Plain knows for that length.
            if let named = PackageCarrier.fromApple(match.carrier), weakCarriers(for: code.key).contains(named) { agreed.carrier = named }
            return agreed
        }
    }

    /// Whether `text` holds a weak code that only Apple's agreement can confirm (and a cue word):
    /// the one case worth asking Apple's detector about.
    public static func needsAgreement(_ text: String, excluding excluded: [NSRange] = []) -> Bool {
        guard mightContain(text), hasCueWord(text) else { return false }
        return candidates(text, excluding: excluded).contains { !$0.isStrong }
    }

    /// Every code `text` could hold for the mentions index: strong forms, and weak forms with a cue
    /// word (no Apple needed: the index is only read for codes the user saved).
    public static func indexable(_ text: String) -> [PackageCode] {
        guard mightContain(text) else { return [] }
        let all = candidates(text, excluding: [])
        if all.allSatisfy(\.isStrong) { return all }
        let cue = hasCueWord(text)
        return all.filter { $0.isStrong || cue }
    }

    /// The one code `text` is, whitespace and line breaks aside, among the `codes` found in it:
    /// a message that is only a tracking code shows as the package alone, with no text bubble
    /// (packages-polish, owner 2026-12-19). Nil when the text holds anything else.
    public static func codeOnly(_ text: String, codes: [PackageCode]) -> PackageCode? {
        guard codes.count == 1, let code = codes.first else { return nil }
        let ns = text as NSString
        guard code.range.location != NSNotFound, NSMaxRange(code.range) <= ns.length else { return nil }
        let before = ns.substring(to: code.range.location)
        let after = ns.substring(from: NSMaxRange(code.range))
        return before.allSatisfy(\.isWhitespace) && after.allSatisfy(\.isWhitespace) ? code : nil
    }

    /// A code typed or pasted into Packages by hand. The person says it is a code, so a weak
    /// form needs no Apple agreement: its own check is enough when it is all that was entered
    /// (spaces and dashes allowed), or when a cue word is beside it in a pasted message. A
    /// strong form is found anywhere in what was pasted. When none of Plain's rules know it, one
    /// run of letters and digits shaped like a code (`packageTypedLength`,
    /// `packageTypedMinimumDigits`) is a code with no carrier (`.other`). Nil for anything else.
    /// Small and synchronous; Packages runs it off the main thread as the field changes.
    public static func typed(_ input: String) -> PackageCode? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // A pasted message is a few lines; a page's text is not a code.
        guard !trimmed.isEmpty, trimmed.utf16.count <= FixedChoices.packageTypedInputLimit else { return nil }
        let whole = NSRange(location: 0, length: (trimmed as NSString).length)
        let found = candidates(trimmed, excluding: [])
        if let strong = found.first(where: \.isStrong) { return strong }
        if let weak = found.first, weak.range == whole || hasCueWord(trimmed) { return weak }
        // Typed in groups ("1234 5678 9012"): the weak forms are contiguous digits.
        let compact = key(trimmed)
        let shaped = !compact.isEmpty && compact.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) }
        guard shaped else { return nil }
        // One code written in groups, not words around a number ("Call me 986578788855"): every
        // group holds a digit, or is a short letter prefix or suffix ("LX", "US").
        let groups = trimmed.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "\u{00A0}" })
        guard groups.allSatisfy({ $0.contains(where: \.isNumber) || $0.count <= 3 }) else { return nil }
        if compact != trimmed, var grouped = candidates(compact, excluding: []).first,
           grouped.range == NSRange(location: 0, length: compact.utf16.count) {
            grouped.range = whole
            grouped.written = trimmed
            return grouped
        }
        let digits = compact.utf8.filter { $0 >= 48 && $0 <= 57 }.count
        guard FixedChoices.packageTypedLength.contains(compact.count), digits >= FixedChoices.packageTypedMinimumDigits else { return nil }
        return PackageCode(range: whole, written: trimmed, key: compact, carrier: .other, isStrong: false)
    }

    // MARK: Rules

    private struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let strong: Bool
        /// The carrier for a normalized key that passes, or nil.
        let accept: @Sendable (String) -> PackageCarrier?
    }

    /// Optional single separator inside a strong code ("1Z 999 AA1 …", "9400 1000 …").
    private static let sep = "[ \\-]?"

    private static func rule(_ body: String, strong: Bool, accept: @escaping @Sendable (String) -> PackageCarrier?) -> Rule {
        // Not inside a longer run of letters and digits.
        let pattern = "(?<![A-Za-z0-9])" + body + "(?![A-Za-z0-9])"
        // swiftlint:disable:next force_try
        return Rule(regex: try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive]), strong: strong, accept: accept)
    }

    /// Strong forms first, longest first, then weak ones (contiguous digits only).
    private static let rules: [Rule] = [
        rule("1Z(?:\(sep)[0-9A-Z]){16}", strong: true) { key in
            ups(key) ? .ups : nil
        },
        rule("9[2-5](?:\(sep)[0-9]){20}", strong: true) { key in
            mod10(Array(key.utf8.dropLast()), check: key.utf8.last!, weights: (3, 1)) ? .usps : nil
        },
        rule("PQ(?:\(sep)[0-9A-Z]){21}", strong: true) { key in
            key.utf8.filter { $0 >= 48 && $0 <= 57 }.count >= 15 ? .correos : nil
        },
        rule("TB[ACM](?:\(sep)[0-9]){12}", strong: true) { _ in .amazon },
        rule("[A-Z]{2}(?:\(sep)[0-9]){9}\(sep)[A-Z]{2}", strong: true) { key in
            s10(key)
        },
        rule("[0-9A-Z]{22}", strong: false) { key in
            // Estafeta's guía: 22 letters and digits, both present; no published check, so weak.
            key.contains(where: \.isLetter) && key.contains(where: \.isNumber) ? .estafeta : nil
        },
        rule("[0-9]{15}", strong: false) { key in
            mod10(Array(key.utf8.dropLast()), check: key.utf8.last!, weights: (3, 1)) ? .fedex : nil
        },
        rule("[0-9]{12}", strong: false) { key in fedex12(key) ? .fedex : nil },
        rule("[0-9]{10}", strong: false) { key in dhl10(key) ? .dhl : nil },
    ]

    /// The carriers a weak key fits by its shape, for Apple's carrier to choose among.
    private static func weakCarriers(for key: String) -> [PackageCarrier] {
        switch key.count {
        case 10: [.dhl]
        case 12, 15: [.fedex]
        case 22: [.estafeta]
        default: []
        }
    }

    private static func candidates(_ text: String, excluding excluded: [NSRange]) -> [PackageCode] {
        let ns = text as NSString
        var taken: [NSRange] = excluded
        var found: [PackageCode] = []
        for rule in rules {
            for match in rule.regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let range = match.range
                guard !taken.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { continue }
                let written = ns.substring(with: range)
                let key = key(written)
                guard let carrier = rule.accept(key) else { continue }
                taken.append(range)
                found.append(PackageCode(range: range, written: written, key: key, carrier: carrier, isStrong: rule.strong))
            }
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    // MARK: Checks

    /// A character's value for the mod-10 checks: a digit, or a letter as UPS counts it (A = 2).
    private static func value(_ byte: UInt8) -> Int {
        if byte >= 48 && byte <= 57 { return Int(byte - 48) }
        return (Int(byte) - 3) % 10
    }

    /// UPS: the 15 characters after `1Z`, odd places once and even places twice, mod 10.
    static func ups(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        // The check character is a digit: a letter there would pass through `value` (G is 8).
        guard bytes.count == 18, (48...57).contains(bytes[17]) else { return false }
        var sum = 0
        for (i, byte) in bytes[2..<17].enumerated() { sum += value(byte) * (i % 2 == 1 ? 2 : 1) }
        return (10 - sum % 10) % 10 == value(bytes[17])
    }

    /// Mod 10 with weights from the right (USPS IMpb and FedEx Ground: 3, 1).
    static func mod10(_ digits: [UInt8], check: UInt8, weights: (Int, Int)) -> Bool {
        var sum = 0
        for (i, byte) in digits.reversed().enumerated() { sum += Int(byte - 48) * (i % 2 == 0 ? weights.0 : weights.1) }
        return (10 - sum % 10) % 10 == Int(check) - 48
    }

    /// UPU S10: weights 8 6 4 2 3 5 9 7 over the eight digits, 11 less the sum mod 11 (10 is 0,
    /// 11 is 5); the country must be one whose post Plain has a page for.
    static func s10(_ key: String) -> PackageCarrier? {
        let bytes = Array(key.utf8)
        guard bytes.count == 13 else { return nil }
        let weights = [8, 6, 4, 2, 3, 5, 9, 7]
        var sum = 0
        for i in 0..<8 { sum += Int(bytes[2 + i] - 48) * weights[i] }
        var check = 11 - sum % 11
        if check == 10 { check = 0 } else if check == 11 { check = 5 }
        guard check == Int(bytes[10]) - 48 else { return nil }
        return PackageCarrier.s10Post(String(key.suffix(2)))
    }

    /// FedEx Express (12 digits): weights 3 1 7 from the left over the first 11, mod 11, mod 10.
    static func fedex12(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard bytes.count == 12 else { return false }
        let weights = [3, 1, 7]
        var sum = 0
        for i in 0..<11 { sum += Int(bytes[i] - 48) * weights[i % 3] }
        return sum % 11 % 10 == Int(bytes[11]) - 48
    }

    /// DHL Express (10 digits): the first nine as a number, mod 7, is the last.
    static func dhl10(_ key: String) -> Bool {
        guard key.count == 10, let body = Int(key.prefix(9)), let check = Int(key.suffix(1)) else { return false }
        return body % 7 == check
    }
}
