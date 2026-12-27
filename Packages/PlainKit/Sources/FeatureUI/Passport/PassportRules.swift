import BrowserCore
import Foundation

// Passport's rules as plain values (docs/messages-auth.md §3, §6.3, §6.4;
// docs/research/messages-share-profile.md §4; docs/research/share-plain.md §3, §5).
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

    public var isDev: Bool { webHost == FixedChoices.messagesDevWebHost }
    public var relyingParty: String { webHost }
    public var sharePlainURL: URL { FixedChoices.sharePlainURL(webHost: webHost) }
    /// Support and ban appeals: this build's server, never a hard-coded host.
    public var supportURL: URL { FixedChoices.messagesSupportURL(webHost: webHost) }
    /// The privacy policy and the terms of use on this build's web host.
    public var privacyPolicyURL: URL { FixedChoices.privacyPolicyURL(webHost: webHost) }
    public var termsURL: URL { FixedChoices.termsURL(webHost: webHost) }

    /// This build's environment. The web host is the one of the server the engine talks to
    /// (`FixedChoices.MessagesServer.resolve`: Plain Dev and every Debug build use dev), so the
    /// passkeys' relying party, the links and the test sign-in never disagree with the engine.
    /// The scheme is the build's own (`plainbrowser.dev` in Plain Dev).
    public static func current(bundle: Bundle = .main) -> PassportEnvironment {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let server = FixedChoices.MessagesServer.resolve(bundleID: bundle.bundleIdentifier, isDebugBuild: debug)
        let scheme = bundle.object(forInfoDictionaryKey: "PlainLinkScheme") as? String ?? "plainbrowser"
        return PassportEnvironment(webHost: server.webHost, scheme: scheme)
    }
}

// MARK: - Handles

/// Why a handle can't be used, as the field says it.
public nonisolated enum HandleProblem: Sendable, Equatable {
    case tooShort, tooLong, characters, start, endDot, doubleDot, digitsOnly
    /// Taken or reserved: the server's answer (the difference tells the user nothing).
    case unavailable

    /// The one line under the field: each names the rule that failed and the fix, in plain
    /// words (docs/research/messages-signin-flow.md; "username", never "handle", on screen).
    public var line: String {
        switch self {
        case .tooShort: String(localized: "Use at least 3 characters.")
        case .tooLong: String(localized: "Use at most 20 characters.")
        case .characters: String(localized: "Use letters, numbers, periods or underscores.")
        case .start: String(localized: "Start with a letter or number.")
        case .endDot: String(localized: "Don't end with a period.")
        case .doubleDot: String(localized: "Don't use two periods in a row.")
        case .digitsOnly: String(localized: "Add a letter.")
        case .unavailable: String(localized: "That username isn't available. Try another.")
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

    /// What Return on Add a Friend's search does (the Find button's rule): look the person up,
    /// say which rule the name breaks, or nothing for an empty field. Digits alone are looked up,
    /// as Find does: the server answers for them.
    public enum SearchReturn: Equatable, Sendable {
        case search(String)
        case explain(HandleProblem)
        case nothing
    }

    public static func searchReturn(_ typed: String) -> SearchReturn {
        let handle = normalize(typed)
        guard !handle.isEmpty else { return .nothing }
        if let problem = problem(handle), problem != .digitsOnly { return .explain(problem) }
        return .search(handle)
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

/// An invite code (docs/messages-auth.md §6.3): 12 Crockford base32 characters. Sign-up is open
/// (decisions, 2026-12-05), so codes are only read from invite links shared before: such a link
/// still opens the Passport.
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

// MARK: - The card's words

/// The words on the card's front (docs/messages-auth.md §6.1).
public nonisolated enum PassportCardText {
    /// "No. 004213": at least six digits.
    public static func number(_ memberNumber: Int) -> String {
        let digits = String(format: "%06d", memberNumber)
        return String(localized: "No. \(digits)", comment: "A member number on the Passport card: short for Number")
    }

    /// "Member since December 2026".
    public static func memberSince(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        String(localized: "Member since \(memberSinceDate(date, locale: locale, timeZone: timeZone))")
    }

    /// "December 2026": the month and year an account was made.
    public static func memberSinceDate(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        return formatter.string(from: date)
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

// MARK: - Email

/// The email step's local help (docs/research/messages-signin-flow.md): a likely typo in a common
/// provider's domain, and the mail apps that can open on this phone.
public nonisolated enum EmailRules {
    /// The providers most people use; a domain one or two letters off one of them is a typo.
    static let commonDomains = [
        "gmail.com", "icloud.com", "me.com", "mac.com", "outlook.com", "hotmail.com", "live.com", "yahoo.com",
        "aol.com", "proton.me", "protonmail.com", "fastmail.com", "gmx.com", "msn.com",
    ]

    /// Real providers one letter off a common one: never "corrected".
    static let otherRealDomains: Set = ["mail.com", "uol.com", "ymail.com", "gmx.net", "gmx.de", "web.de", "email.com", "aim.com"]

    /// "ana@gmail.com" for "ana@gmial.com"; nil when the domain is a known one, or nothing
    /// common is close.
    public static func suggestion(for typed: String) -> String? {
        let email = typed.trimmingCharacters(in: .whitespaces).lowercased()
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].count >= 4 else { return nil }
        let domain = String(parts[1])
        guard !commonDomains.contains(domain), !otherRealDomains.contains(domain) else { return nil }
        var best: (domain: String, distance: Int)?
        for candidate in commonDomains {
            let d = distance(domain, candidate)
            if d <= 2, d < (best?.distance ?? .max) { best = (candidate, d) }
        }
        guard let best else { return nil }
        // A short domain two letters off is likely another real one ("aol.co" is a typo, "uol.com" not).
        if best.distance == 2, domain.count < 8 { return nil }
        return "\(parts[0])@\(best.domain)"
    }

    /// Levenshtein distance, with a swap of two neighbors counted as one edit.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1) }
            }
        }
        return d[a.count][b.count]
    }

    /// A mail app Open Mail offers: its name and the address that opens its inbox. Each scheme is
    /// listed in the app's `LSApplicationQueriesSchemes`, so `canOpenURL` can see it.
    public struct MailApp: Sendable, Equatable, Identifiable {
        public let name: String
        public let url: URL
        public var id: String { name }
    }

    public static let mailApps: [MailApp] = [
        MailApp(name: "Mail", url: URL(string: "message://")!),
        MailApp(name: "Gmail", url: URL(string: "googlegmail://")!),
        MailApp(name: "Outlook", url: URL(string: "ms-outlook://")!),
        MailApp(name: "Spark", url: URL(string: "readdle-spark://")!),
        MailApp(name: "Yahoo Mail", url: URL(string: "ymail://")!),
        MailApp(name: "Proton Mail", url: URL(string: "protonmail://")!),
        MailApp(name: "Fastmail", url: URL(string: "fastmail://")!),
    ]
}
