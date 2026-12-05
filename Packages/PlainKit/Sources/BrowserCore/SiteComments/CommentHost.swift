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
              // Foundation hands the host over in ASCII (IDNA, `xn--…`), however it was typed.
              let host = url.host(percentEncoded: false),
              // An escaped ASCII character in the host (`exa%2Emple.com`) is not a name anyone
              // typed: the server would read it differently, so it has no key.
              url.host(percentEncoded: true).map({ !hasEscapedASCII($0) }) == true else { return nil }
        return key(forHost: host)
    }

    /// The key for a host name alone (a link in a comment, a card's fragment).
    public static func key(forHost name: String) -> String? {
        var host = name.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= maxLength,
              // ASCII letters, digits, hyphens and dots only: an IPv6 literal, a percent escape or
              // a name IDNA could not encode has no key.
              host.utf8.allSatisfy({ isNameByte($0) }) else { return nil }
        var labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty), let last = labels.last,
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

    private static func hasEscapedASCII(_ host: String) -> Bool {
        let bytes = Array(host.utf8)
        for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "%") {
            guard index + 1 < bytes.count else { return true }
            // `%0x` to `%7x` is an ASCII character; `%8x` and up is part of an international name.
            if bytes[index + 1] < UInt8(ascii: "8") { return true }
        }
        return false
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."): true
        default: false
        }
    }
}
