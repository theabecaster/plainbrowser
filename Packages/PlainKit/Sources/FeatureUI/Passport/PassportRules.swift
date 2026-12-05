import BrowserCore
import Foundation

// Passport's rules as plain values (docs/messages-auth.md §3, §6.3, §6.4;
// docs/research/messages-share-profile.md §4, §5.1; docs/research/share-plain.md §3, §5).
// Foundation only, nonisolated, tested on macOS.

/// The hosts and the link scheme of this build (docs/messages-auth.md §3). They follow the
/// bundle suffix through `PlainLinkScheme` in the Info.plist, so no runtime switch exists.
public nonisolated struct PassportEnvironment: Sendable, Equatable {
    /// Where `/@handle`, `/join` and `/get` live; also the passkeys' relying party id.
    public let webHost: String
    /// Plain's own link scheme: `plainbrowser`, or `plainbrowser.dev` in Plain Dev.
    public let scheme: String

    public init(webHost: String, scheme: String) {
        self.webHost = webHost
        self.scheme = scheme
    }

    public static let dev = PassportEnvironment(webHost: FixedChoices.messagesDevWebHost, scheme: FixedChoices.messagesDevScheme)
    public static let prod = PassportEnvironment(webHost: FixedChoices.messagesProdWebHost, scheme: "plainbrowser")

    public var isDev: Bool { scheme == FixedChoices.messagesDevScheme }
    public var relyingParty: String { webHost }
    public var sharePlainURL: URL { FixedChoices.sharePlainURL(webHost: webHost) }

    /// This build's environment: Plain Dev (scheme `plainbrowser.dev`) is `dev`, all else `prod`.
    public static func current(bundle: Bundle = .main) -> PassportEnvironment {
        let scheme = bundle.object(forInfoDictionaryKey: "PlainLinkScheme") as? String
        return scheme == FixedChoices.messagesDevScheme ? .dev : .prod
    }
}

// MARK: - Handles

/// Why a handle can't be used, as the field says it.
public nonisolated enum HandleProblem: Sendable, Equatable {
    case tooShort, tooLong, characters, start, endDot, doubleDot, digitsOnly
    /// Taken or reserved: the server's answer (the difference tells the user nothing).
    case unavailable

    /// The one line under the field. "Handle unavailable" is placement §9's wording; the rest
    /// name the rule that failed, so the fix is plain.
    public var line: String {
        switch self {
        case .tooShort: "At least 3 characters."
        case .tooLong: "At most 20 characters."
        case .characters: "Letters, numbers, . and _ only."
        case .start: "Start with a letter or number."
        case .endDot: "Can't end with a dot."
        case .doubleDot: "Can't have two dots in a row."
        case .digitsOnly: "Add a letter."
        case .unavailable: "Handle unavailable"
        }
    }
}

/// The handle rules the app checks as the user types (docs/messages-auth.md §6.4, rules 1 to 4).
/// The server is the authority and checks the rest (reserved names, taken).
public nonisolated enum HandleRules {
    /// What the field keeps of what was typed: lowercase, no `@` in front, no spaces.
    public static func normalize(_ typed: String) -> String {
        var text = typed.lowercased().filter { !$0.isWhitespace }
        while text.hasPrefix("@") { text.removeFirst() }
        return text
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "0"..."9", ".", "_": true
        default: false
        }
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "0"..."9": true
        default: false
        }
    }

    /// The first rule a normalized handle breaks, in the order a person would fix them.
    public static func problem(_ handle: String) -> HandleProblem? {
        let scalars = Array(handle.unicodeScalars)
        if !scalars.allSatisfy(isAllowed) { return .characters }
        if let first = scalars.first, !isLetterOrDigit(first) { return .start }
        if handle.contains("..") { return .doubleDot }
        if scalars.count > FixedChoices.handleLength.upperBound { return .tooLong }
        if scalars.count < FixedChoices.handleLength.lowerBound { return .tooShort }
        if scalars.last == "." { return .endDot }
        if scalars.allSatisfy({ ("0"..."9").contains($0) }) { return .digitsOnly }
        return nil
    }

    /// A first handle from the name Apple shared (docs/research/messages.md §7.2): the given
    /// name, with the family name when the given name alone is too short. The name itself never
    /// leaves the device. Nil when nothing usable comes out.
    public static func suggestion(givenName: String?, familyName: String?) -> String? {
        func plain(_ text: String?) -> String {
            let folded = (text ?? "").folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            return String(String.UnicodeScalarView(folded.unicodeScalars.filter(isLetterOrDigit)))
        }
        let given = plain(givenName)
        let family = plain(familyName)
        var handle = given
        if handle.count < FixedChoices.handleLength.lowerBound, !family.isEmpty {
            handle = given.isEmpty ? family : given + "." + family
        }
        handle = String(handle.prefix(FixedChoices.handleLength.upperBound))
        while handle.hasSuffix(".") { handle.removeLast() }
        return problem(handle) == nil ? handle : nil
    }
}

// MARK: - Invite codes

/// An invite code (docs/messages-auth.md §6.3): 12 Crockford base32 characters.
public nonisolated enum InviteCode {
    static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static let length = 12

    /// Auth §6.3's normal form, or nil when it is no code: spaces and `-` removed, uppercase,
    /// `I` and `L` read as `1`, `O` as `0`; `U`, any other character or another length refused.
    public static func normalize(_ typed: String) -> String? {
        var out = ""
        for character in typed.uppercased() {
            switch character {
            case " ", "-": continue
            case "I", "L": out.append("1")
            case "O": out.append("0")
            default:
                guard alphabet.contains(character) else { return nil }
                out.append(character)
            }
        }
        return out.count == length ? out : nil
    }

    /// As shown: `XXXX-XXXX-XXXX`.
    public static func display(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 4).map { offset in
            let start = code.index(code.startIndex, offsetBy: offset)
            return String(code[start..<(code.index(start, offsetBy: 4, limitedBy: code.endIndex) ?? code.endIndex)])
        }.joined(separator: "-")
    }

    /// The field's text while typing: what can be part of a code, grouped in fours.
    public static func typing(_ typed: String) -> String {
        let kept = typed.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(length)
        return display(String(kept))
    }

    /// The link Invite a Friend shares: the code in the fragment, which never reaches a server
    /// or a log (docs/research/share-plain.md).
    public static func link(_ code: String, environment: PassportEnvironment) -> URL {
        URL(string: "https://\(environment.webHost)/join#\(code)")!
    }

    /// The code in what was pasted or typed: a bare code, or an invite link of this build's own
    /// web host or scheme (share-plain §5, step 4b). Anything else is refused.
    public static func extract(from text: String, environment: PassportEnvironment) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = normalize(trimmed) { return code }
        guard let url = URL(string: trimmed), case .invite(let code)? = PassportLink.parse(url, environment: environment) else { return nil }
        return code
    }
}

// MARK: - The Passport code

/// What a Passport card's QR and Share My Link carry
/// (docs/research/messages-share-profile.md §4): the handle, the key fingerprint `k`, and on the
/// card only a one-time number `n`.
public nonisolated struct PassportCode: Sendable, Equatable {
    public var handle: String
    public var k: String?
    public var n: String?

    public init(handle: String, k: String? = nil, n: String? = nil) {
        self.handle = handle
        self.k = k
        // `n` travels only beside `k` (the grammar).
        self.n = k == nil ? nil : n
    }

    /// The code as a web link: `https://<host>/@<handle>#k=<22>&n=<22>`.
    public func webString(_ environment: PassportEnvironment) -> String {
        "https://\(environment.webHost)/@\(handle)" + fragment
    }

    public func webURL(_ environment: PassportEnvironment) -> URL { URL(string: webString(environment))! }

    private var fragment: String {
        guard let k else { return "" }
        return "#k=\(k)" + (n.map { "&n=\($0)" } ?? "")
    }

    /// 22 base64url characters of 16 bytes: the last holds 2 bits, so it is one of `A Q g w`.
    static func isB22(_ text: Substring) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 22, let last = scalars.last, "AQgw".unicodeScalars.contains(last) else { return false }
        return scalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "-", "_": true
            default: false
            }
        }
    }

    /// The grammar, applied to the raw string before any decoding. Anything else is "not a Plain
    /// code": another host or scheme, upper case, a port, a query, `%`, a trailing slash, other
    /// fragment members, `n` before or without `k`.
    public static func parse(_ raw: String, environment: PassportEnvironment) -> PassportCode? {
        guard raw.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), !raw.contains("%") else { return nil }
        let rest: Substring
        let web = "https://\(environment.webHost)/@"
        let app = "\(environment.scheme)://add/"
        if raw.hasPrefix(web) {
            rest = raw.dropFirst(web.count)
        } else if raw.hasPrefix(app) {
            rest = raw.dropFirst(app.count)
        } else {
            return nil
        }
        let parts = rest.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let handle = String(parts[0])
        // Rules 1 to 3 of auth §6.4 (digits-only is the server's to refuse).
        switch HandleRules.problem(handle) {
        case nil, .digitsOnly?: break
        default: return nil
        }
        guard parts.count == 2 else { return PassportCode(handle: handle) }
        let members = parts[1].split(separator: "&", omittingEmptySubsequences: false)
        guard (1...2).contains(members.count), members[0].hasPrefix("k="), isB22(members[0].dropFirst(2)) else { return nil }
        var code = PassportCode(handle: handle, k: String(members[0].dropFirst(2)))
        if members.count == 2 {
            guard members[1].hasPrefix("n="), isB22(members[1].dropFirst(2)) else { return nil }
            code.n = String(members[1].dropFirst(2))
        }
        return code
    }
}

/// A link of Plain's own that Passport acts on, however it arrived: the system camera, AirDrop, a
/// message, a paste, the `/@` and `/join` pages' Open in Plain button.
public nonisolated enum PassportLink: Sendable, Equatable {
    /// Someone's Passport link. `n` is never read from a link (share-profile §5.3).
    case add(PassportCode)
    /// An invite to Messages: the normalized code.
    case invite(String)

    public static func parse(_ url: URL, environment: PassportEnvironment) -> PassportLink? {
        let raw = url.absoluteString
        if var code = PassportCode.parse(raw, environment: environment) {
            code.n = nil
            return .add(code)
        }
        for prefix in ["https://\(environment.webHost)/join#", "\(environment.scheme)://join#"] where raw.hasPrefix(prefix) {
            return InviteCode.normalize(String(raw.dropFirst(prefix.count))).map(PassportLink.invite)
        }
        return nil
    }

    /// Whether a page address is one Plain handles itself instead of loading (plan §7.5).
    public static func isPassportLink(_ url: URL, environment: PassportEnvironment = .current()) -> Bool {
        parse(url, environment: environment) != nil
    }
}

// MARK: - Live codes

/// The one-time numbers of the codes this phone has drawn (share-profile §5.1): each lives
/// `FixedChoices.metCodeLife` from its issue on a monotonic clock, at most
/// `FixedChoices.metCodesMax` at once, in memory only, and each matches once.
public nonisolated struct LiveCodes: Sendable {
    private var codes: [(n: String, issued: ContinuousClock.Instant)] = []
    private let make: @Sendable () -> String

    public init(make: @escaping @Sendable () -> String = LiveCodes.random) {
        self.make = make
    }

    /// 16 random bytes as 22 base64url characters.
    public static func random() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func isLive(_ issued: ContinuousClock.Instant, _ now: ContinuousClock.Instant) -> Bool {
        now - issued < .seconds(FixedChoices.metCodeLife)
    }

    /// The number for a code being drawn now: the newest while it is live (a flip to the front
    /// and back keeps it), else a new one.
    public mutating func current(now: ContinuousClock.Instant) -> String {
        if let newest = codes.last, isLive(newest.issued, now) { return newest.n }
        return issue(now: now)
    }

    /// A new number; the oldest goes when there are more than the cap.
    @discardableResult
    public mutating func issue(now: ContinuousClock.Instant) -> String {
        codes.removeAll { !isLive($0.issued, now) }
        let n = make()
        codes.append((n, now))
        if codes.count > FixedChoices.metCodesMax { codes.removeFirst(codes.count - FixedChoices.metCodesMax) }
        return n
    }

    /// When the newest number dies, for the code on screen to renew itself.
    public func expiry(of n: String) -> ContinuousClock.Instant? {
        codes.first { $0.n == n }.map { $0.issued + .seconds(FixedChoices.metCodeLife) }
    }

    /// One match per number: true once, while it is live.
    public mutating func consume(_ n: String, now: ContinuousClock.Instant) -> Bool {
        guard let index = codes.firstIndex(where: { $0.n == n }) else { return false }
        let live = isLive(codes[index].issued, now)
        codes.remove(at: index)
        return live
    }

    /// Sign-out drops them all.
    public mutating func clear() { codes = [] }

    public var count: Int { codes.count }
}

// MARK: - The card's words

/// The words on the card's front (docs/messages-auth.md §6.1).
public nonisolated enum PassportCardText {
    /// "No. 004213": at least six digits.
    public static func number(_ memberNumber: Int) -> String {
        "No. " + String(format: "%06d", memberNumber)
    }

    /// "Member since December 2026".
    public static func memberSince(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        return "Member since " + formatter.string(from: date)
    }

    /// A date in a footer: "December 9", with the time when it is today (share-plain §2).
    public static func footerDate(_ date: Date, now: Date = Date(), locale: Locale = .current, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return "today at " + formatter.string(from: date)
        }
        formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        return "on " + formatter.string(from: date)
    }
}
