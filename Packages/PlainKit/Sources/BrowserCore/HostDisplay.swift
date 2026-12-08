import Foundation
import Synchronization

/// A host as the address pill shows it: the site's own name, and what stands before it.
///
/// `site` is the registrable domain ("apple.com" of "developer.apple.com", "bbc.co.uk" of
/// "news.bbc.co.uk"): the part someone registered, which says whose page this is. `subdomain` is
/// the rest ("developer.", with its dot), which the site's owner chose and an attacker can fill
/// with any name ("apple.com.evil.example" is evil.example's). The pill shows the subdomain
/// dimmed, drops it first when the room is short, and never cuts `site` while anything else can
/// give way (docs/decisions.md, "The pill shows the site").
public struct HostParts: Equatable, Sendable {
    /// What stands before the site, with its trailing dot; empty when the host is the site.
    public let subdomain: String
    /// The registrable domain, or the whole host when none is known.
    public let site: String
    /// `site` is a registrable domain from the Public Suffix List. False for an IP address, a
    /// one-label name (localhost), a name whose ending is not on the list (printer.lan) and a
    /// public suffix itself (github.io): those are shown whole, and cut at the head when they
    /// must be, as before.
    public let isRegistrable: Bool

    /// The host as shown when there is room: all of it, less a leading "www.".
    public var whole: String { subdomain + site }

    public init(subdomain: String, site: String, isRegistrable: Bool) {
        self.subdomain = subdomain
        self.site = site
        self.isRegistrable = isRegistrable
    }
}

public enum HostDisplay {
    /// `host` (as `URL.host()` gives it: lowercase, international names in their ASCII form) split
    /// for the pill. A leading "www." is dropped, but never when it is part of the site itself
    /// ("www.co.uk" is a registrable domain: shown as "co.uk" it would name a suffix, not a site).
    /// Answers are kept per host: a page's pill asks on every chrome update.
    public static func parts(of host: String) -> HostParts {
        if let known = cache.withLock({ $0[host] }) { return known }
        let parts = split(host)
        cache.withLock { cache in
            // A browsing session sees few hosts; a flood of them (a redirect chain) starts over.
            if cache.count >= FixedChoices.hostDisplayCacheLimit { cache.removeAll(keepingCapacity: true) }
            cache[host] = parts
        }
        return parts
    }

    private static let cache = Mutex<[String: HostParts]>([:])

    /// The host the pill shows for `url`: as `URL.host()` gives it, always ASCII and never decoded
    /// to Unicode, so no look-alike letter can show (docs/decisions.md, "International hosts in
    /// the pill"). Every `xn--` label shows as it is, valid or not. One case is mapped: a URL
    /// Foundation made from Unicode text ("https://bücher.de" before WebKit commits it) keeps its
    /// host percent-escaped ("b%C3%BCcher.de"); it shows in the ASCII form WebKit will load
    /// ("xn--bcher-kva.de"). An escaped ASCII character ("exa%2Emple.com": unescaped, another
    /// name) or a host with no ASCII form stays escaped and is shown whole. Nil without a host.
    public static func host(of url: URL) -> String? {
        guard let encoded = url.host(), !encoded.isEmpty else { return nil }
        guard encoded.utf8.contains(UInt8(ascii: "%")), !hasEscapedASCII(encoded),
              let plain = url.host(percentEncoded: false), !plain.isEmpty,
              plain.utf8.allSatisfy({ $0 < 0x80 && $0 != UInt8(ascii: "%") }) else { return encoded }
        return plain.lowercased()
    }

    /// `host` (percent-encoded) holds an escaped ASCII character: `%0x` to `%7x`. `%8x` and up are
    /// bytes of a character outside ASCII.
    static func hasEscapedASCII(_ host: String) -> Bool {
        let bytes = Array(host.utf8)
        for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "%") {
            guard index + 1 < bytes.count else { return true }
            if bytes[index + 1] < UInt8(ascii: "8") { return true }
        }
        return false
    }

    static func split(_ host: String) -> HostParts {
        let lowered = host.lowercased()
        // A name written with its root dot ("example.com.") is the same site: looked up without
        // it, shown with it.
        let rooted = lowered.count > 1 && lowered.hasSuffix(".") && !lowered.hasSuffix("..")
        let name = rooted ? String(lowered.dropLast()) : lowered
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        // Only a name in its plain ASCII form is looked up: letters, digits and hyphens, at most a
        // DNS name's 253 characters. A percent-encoded label ("%67ithub.io") or raw Unicode would
        // miss its rule and be split at the wrong label, so such a host is shown whole.
        guard labels.count > 1, name.utf8.count <= 253, labels.allSatisfy(isPlainLabel),
              !isAddress(name, last: labels[labels.count - 1]),
              let suffixLabels = PublicSuffixList.suffixLabelCount(labels), suffixLabels < labels.count
        else {
            return HostParts(subdomain: "", site: droppingWWW(host), isRegistrable: false)
        }
        let siteStart = labels.count - suffixLabels - 1
        var before = labels[..<siteStart]
        if before.first == "www" { before = before.dropFirst() }
        let site = labels[siteStart...].joined(separator: ".") + (rooted ? "." : "")
        let subdomain = before.isEmpty ? "" : before.joined(separator: ".") + "."
        return HostParts(subdomain: subdomain, site: site, isRegistrable: true)
    }

    private static func isPlainLabel(_ label: Substring) -> Bool {
        !label.isEmpty && label.utf8.allSatisfy { byte in
            (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte == 45 || byte == 95
        }
    }

    /// A host with no known site keeps the pill's older rule: "www." goes when a name follows it.
    private static func droppingWWW(_ host: String) -> String {
        host.hasPrefix("www.") && host.count > 4 ? String(host.dropFirst(4)) : host
    }

    /// An IP address: IPv6 in its brackets, or a name whose last label is a number (the URL
    /// standard reads every such host as IPv4, "0x7f.1" included). Its dots are not labels.
    private static func isAddress(_ name: String, last: Substring) -> Bool {
        if name.hasPrefix("[") || name.contains(":") { return true }
        if last.allSatisfy(\.isASCIIDigit) { return true }
        let hex = last.dropFirst(2)
        return last.hasPrefix("0x") && hex.allSatisfy(\.isHexDigit)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// The Public Suffix List (publicsuffix.org, MPL-2.0): the endings under which anyone can
/// register a name ("com", "co.uk", and private ones such as "github.io"). The rules are text
/// in the binary (`PublicSuffixRules`), sorted, so a lookup is a binary search over that text:
/// nothing to load, parse or keep in memory, and no file to read.
enum PublicSuffixList {
    /// How many of `labels`' last labels are the public suffix; nil when no rule of the list
    /// matches. The list's own fallback (an unknown ending is a suffix of one label) is not
    /// applied: an ending the list does not know is not a site the pill can vouch for.
    static func suffixLabelCount(_ labels: [Substring]) -> Int? {
        let count = labels.count
        // The name's suffixes, longest first: "a.b.co.uk", "b.co.uk", "co.uk", "uk".
        var suffixes: [String] = []
        suffixes.reserveCapacity(count)
        for start in 0..<count { suffixes.append(labels[start...].joined(separator: ".")) }
        // An exception rule ("!www.ck") wins over every other: its name is registrable, so the
        // suffix is the rule less its first label.
        for start in 0..<count where contains("!" + suffixes[start]) { return count - start - 1 }
        // Otherwise the longest rule: the name itself ("co.uk"), or a wildcard over its first
        // label ("*.ck" for "anything.ck").
        for start in 0..<count {
            if contains(suffixes[start]) { return count - start }
            if start + 1 < count, contains("*." + suffixes[start + 1]) { return count - start }
        }
        return nil
    }

    /// `rule` is a line of the list.
    static func contains(_ rule: String) -> Bool {
        var rule = rule
        return rule.withUTF8 { wanted in
            PublicSuffixRules.text.withUTF8Buffer { text in
                var low = 0, high = text.count
                while low < high {
                    // The line around the middle byte.
                    var start = low + (high - low) / 2
                    while start > low, text[start - 1] != newline { start -= 1 }
                    var end = start
                    while end < high, text[end] != newline { end += 1 }
                    let order = compare(wanted, UnsafeBufferPointer(rebasing: text[start..<end]))
                    if order == 0 { return true }
                    if order < 0 { high = start } else { low = min(end + 1, high) }
                }
                return false
            }
        }
    }

    private static let newline = UInt8(ascii: "\n")

    /// Byte order, as the generator sorted the lines.
    private static func compare(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int {
        let shared = min(a.count, b.count)
        for index in 0..<shared where a[index] != b[index] { return a[index] < b[index] ? -1 : 1 }
        return a.count - b.count
    }
}
