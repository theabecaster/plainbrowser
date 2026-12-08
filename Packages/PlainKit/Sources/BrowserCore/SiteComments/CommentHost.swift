import Foundation

/// Which Site Comments thread a page belongs to: its host (docs/research/site-comments.md,
/// section 4). Paths never matter, subdomains are their own hosts, and only leading `www` labels
/// fold. The server runs the same table and refuses (`bad_host`) any key these steps would change.
///
/// Pure and cheap (string work and one set lookup): the page sheet asks it when it opens, never
/// on navigation.
public enum CommentHost {
    /// The key for the committed URL of the page on screen (with Reader open, the article's), or
    /// nil where there is no Site Comments: a private tab, a scheme that is not the web's, a
    /// developer's port, a private machine or network.
    public static func key(for url: URL?, isPrivate: Bool = false) -> String? {
        guard !isPrivate, let url, let scheme = url.scheme?.lowercased() else { return nil }
        let defaultPort: Int
        switch scheme {
        case "http": defaultPort = 80
        case "https": defaultPort = 443
        default: return nil
        }
        // A name or password in the address, or a port that is not the scheme's own: not a site.
        guard url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil,
              url.port == nil || url.port == defaultPort,
              // WebKit hands the page's host over in ASCII (`xn--…`); a URL made from typed text
              // may keep it in Unicode: `key(forHost:)` maps both the same way.
              let host = url.host(percentEncoded: false),
              // A `%` in the host as written is an escape: decoded, it could name another host
              // (`exa%2Emple.com`) or cut one short (`%00`), so it has no key, never decoded. The
              // server refuses it too (`bad_host`). `encodedHost` is the host as the address has
              // it (`xn--…` for one typed in Unicode); `host(percentEncoded: true)` would escape a
              // Unicode host itself (`b%C3%BCcher.de`) and refuse a real site.
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost.map({ !$0.contains("%") }) == true,
              !host.contains("%") else { return nil }
        return key(forHost: host)
    }

    /// The pinned host mapping (docs/messages-api.md §16a, "Host mapping"): the URL Standard's
    /// domain to ASCII (UTS 46 ToASCII, nontransitional, CheckBidi and CheckJoiners on,
    /// CheckHyphens and STD3 rules off), then lowercase; nil when it refuses the name. The server
    /// runs the same rule, and both pass `comment-host-idna.json`, so a host typed in Unicode
    /// lands in the thread its page has. A name with a character outside ASCII goes through
    /// Foundation's URL host (unescaped: the escaped form is UTF-8 percent escapes) on NFC input
    /// (ICU, as WebKit maps the page's own address); an ASCII
    /// name is only lowercased, its `xn--` labels checked. String work only, a few microseconds,
    /// and only for a name outside ASCII or with an `xn--` label: a page's address from WebKit is
    /// already ASCII.
    public static func ascii(forHost name: String) -> String? {
        ascii(forHost: name, keepsLegacyLabels: false)
    }

    /// `ascii(forHost:)`, and with `keepsLegacyLabels` an `xn--` label the server's own mapping
    /// accepted before 2026-12-08 as well (`isLegacyLabel`): the key steps take both, as the
    /// server's do, so the set of keys is the same on both sides (messages-api.md §16a: "the set
    /// of accepted keys never shrinks"). The domain-to-ASCII result itself stays the browser's.
    static func ascii(forHost name: String, keepsLegacyLabels: Bool) -> String? {
        // A `%` is refused, never decoded (`key(for:)` says why).
        guard !name.contains("%") else { return nil }
        let mapped: String
        if name.utf8.allSatisfy({ $0 < 0x80 }) {
            mapped = name.lowercased()
        } else {
            // A URL's host is one label sequence: anything that would end it is not a name.
            // Trailing dots are kept as they are (Foundation refuses the empty labels a second one
            // makes; the key steps refuse them after).
            let body = name.reversed().drop { $0 == "." }.reversed()
            let dots = String(repeating: ".", count: name.count - body.count)
            guard !body.isEmpty, !name.unicodeScalars.contains(where: { "/?#@:[]\\%".unicodeScalars.contains($0) || $0.value < 0x21 }),
                  let host = URL(string: "https://" + String(body).precomposedStringWithCanonicalMapping + "/")?.host(percentEncoded: false),
                  host.utf8.allSatisfy({ $0 < 0x80 }), !host.contains("%") else { return nil }
            mapped = host.lowercased() + dots
        }
        // Every `xn--` label must be what the mapping makes of its own Unicode form (UTS 46
        // validity), or it would be a second name for a host, or none.
        for label in mapped.split(separator: ".", omittingEmptySubsequences: false) where label.hasPrefix("xn--") {
            guard let unicode = Punycode.decode(label.dropFirst(4)),
                  isBrowserLabel(label, unicode: unicode) || keepsLegacyLabels && isLegacyLabel(label, unicode: unicode)
            else { return nil }
        }
        return mapped
    }

    /// The browser's rule: `label` is what the URL Standard's mapping makes of its own Unicode
    /// form, so a browser loads it as it is.
    private static func isBrowserLabel(_ label: Substring, unicode: String) -> Bool {
        guard unicode.unicodeScalars.contains(where: { $0.value >= 0x80 }),
              !unicode.unicodeScalars.contains(where: { "./?#@:[]\\%".unicodeScalars.contains($0) || $0.value < 0x21 })
        else { return false }
        // In a name of two labels: Foundation leaves a single label as it is.
        return URL(string: "https://" + unicode + ".com/")?.host(percentEncoded: false)?.lowercased() == label + ".com"
    }

    /// The rule of the server's own mapping before 2026-12-08 (NFKC, lowercase, Punycode; the
    /// server's `legacyPunyLabel`), close to IDNA 2003: the Unicode form has a character outside
    /// ASCII, every such character is a letter, mark, number, symbol or punctuation the server's
    /// Unicode tables know (`legacyUnicodeVersion`), lowercase and NFKC change nothing, and
    /// encoding it gives `label` back. A browser refuses some of these labels (a leading
    /// combining mark, a bidi mix, Cherokee small letters); they still name a thread, shown only
    /// in the ASCII form, so no look-alike letter ever shows.
    private static func isLegacyLabel(_ label: Substring, unicode: String) -> Bool {
        var outside = false
        for scalar in unicode.unicodeScalars where !scalar.isASCII {
            outside = true
            guard scalar != "\u{FFFD}", let age = scalar.properties.age,
                  age.major < legacyUnicodeVersion.major
                    || age.major == legacyUnicodeVersion.major && age.minor <= legacyUnicodeVersion.minor,
                  legacyCategories.contains(scalar.properties.generalCategory) else { return false }
        }
        // Scalar by scalar, as the server compares bytes: Swift's `==` takes canonically equal
        // strings as equal ("e" and a combining acute is "é" to it), which would let a label
        // NFKC changes through.
        guard outside, unicode.lowercased().precomposedStringWithCompatibilityMapping.unicodeScalars.elementsEqual(unicode.unicodeScalars),
              let back = Punycode.encode(unicode) else { return false }
        return "xn--" + back == label
    }

    /// The Unicode version of the server's tables (Go 1.27's `unicode` and `x/text/unicode/norm`):
    /// a character assigned later is unassigned there, so the legacy rule refuses it here too.
    /// Raise it with the server's Go.
    static let legacyUnicodeVersion = (major: 17, minor: 0)

    /// Go's `unicode.L`, `M`, `N`, `S` and `P`.
    private static let legacyCategories: Set<Unicode.GeneralCategory> = [
        .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
        .nonspacingMark, .spacingMark, .enclosingMark,
        .decimalNumber, .letterNumber, .otherNumber,
        .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol,
        .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
        .initialPunctuation, .finalPunctuation, .otherPunctuation,
    ]

    /// The key for a host name alone (a link in a comment, a card's fragment), typed in ASCII or
    /// Unicode.
    public static func key(forHost name: String) -> String? {
        guard var host = ascii(forHost: name, keepsLegacyLabels: true) else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= maxLength,
              // ASCII letters, digits, hyphens and dots only: an IPv6 literal, a percent escape or
              // a name IDNA could not encode has no key.
              host.utf8.allSatisfy({ isNameByte($0) }) else { return nil }
        var labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy(isKeyLabel), let last = labels.last,
              delegatedTopLevelDomains.contains(last),
              !privateSuffixes.contains(where: { host.hasSuffix("." + $0) }) else { return nil }
        // `www.` is the same site by convention; nothing else folds.
        while labels.count > 2, labels[0] == "www" { labels.removeFirst() }
        return labels.joined(separator: ".")
    }

    /// `host` is already a key: the steps above leave it as it is.
    public static func isKey(_ host: String) -> Bool { key(forHost: host) == host }

    /// A host name's longest, in bytes (DNS).
    static let maxLength = 253

    /// Hosts ending in these name a private machine or network: the tap would send that name to
    /// Plain. An IP address, a single label (`localhost`) and an undelegated last label are
    /// refused by the checks above.
    static let privateSuffixes = [
        "localhost", "local", "internal", "lan", "home.arpa", "arpa", "onion", "test", "example", "invalid", "ts.net",
    ]

    /// For the test that holds this list to the server's file.
    public static var topLevelDomainCount: Int { delegatedTopLevelDomains.count }
    /// Delegated top-level domains that are refused all the same (`arpa`, `onion` is not one).
    public static var privateNames: Set<String> { Set(privateSuffixes) }

    /// A key's label: 1 to 63 bytes, no hyphen at either end, and hyphens in the third and fourth
    /// places only in an `xn--` label (checked by `ascii(forHost:)`).
    private static func isKeyLabel(_ label: Substring) -> Bool {
        let bytes = label.utf8
        guard (1...63).contains(bytes.count), bytes.first != UInt8(ascii: "-"), bytes.last != UInt8(ascii: "-") else { return false }
        if bytes.count >= 4, Array(bytes.dropFirst(2).prefix(2)) == [UInt8(ascii: "-"), UInt8(ascii: "-")] { return label.hasPrefix("xn--") }
        return true
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."): true
        default: false
        }
    }
}
