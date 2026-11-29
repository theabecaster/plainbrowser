import Foundation

/// The Public Suffix List (https://publicsuffix.org, MPL-2.0), both its ICANN and private
/// sections, so `alice.github.io` and `bob.github.io` are two sites, as browsers treat them for
/// cookies. Bundled as a generated string literal (`PublicSuffixRules.swift`, refreshed by
/// tools/psl/generate.sh; docs/decisions.md, "Site chat keys: the Public Suffix List, built in").
///
/// Built once, on first use (`shared`), from the literal in place: about 3 ms and 550 KB of heap
/// on an M-series Mac (10.5k rules). Only site chat uses it, and only off the main thread
/// (`ChatKey.keys`); nothing touches it at launch. A lookup is a few hash-set probes, under 1 µs.
struct PublicSuffixList: Sendable {
    static let shared = PublicSuffixList(source: source)

    /// Plain rules (`co.uk`), wildcard rules without their `*.` (`ck` for `*.ck`) and exception
    /// rules without their `!` (`www.ck` for `!www.ck`). Substrings of the literal: no copies.
    private let rules: Set<Substring>
    private let wildcards: Set<Substring>
    private let exceptions: Set<Substring>

    /// The number of rules, for the tests.
    var count: Int { rules.count + wildcards.count + exceptions.count }

    init(source: String) {
        var rules = Set<Substring>(minimumCapacity: 10_500)
        var wildcards = Set<Substring>()
        var exceptions = Set<Substring>()
        for line in source.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("!") {
                exceptions.insert(line.dropFirst())
            } else if line.hasPrefix("*.") {
                wildcards.insert(line.dropFirst(2))
            } else {
                rules.insert(line)
            }
        }
        self.rules = rules
        self.wildcards = wildcards
        self.exceptions = exceptions
    }

    /// The host's public suffix by the list's algorithm (https://publicsuffix.org/list/): an
    /// exception rule wins, else the longest matching rule, else the last label (the implicit `*`).
    /// `host` is lowercase ASCII (punycode) without a trailing dot; nil when it has an empty label.
    func publicSuffix(of host: String) -> Substring? { match(host)?.suffix }

    /// The public suffix, whether a rule of the list named it, and whether a wildcard rule
    /// (`*.run.app`) did, so the suffix's first label is the host's own, not the list's.
    /// `isListed` is false when only the implicit `*` matched: the top-level domain is not in the
    /// list (`payroll.corp`), which for chat means an internal name, not a public site.
    func match(_ host: String) -> (suffix: Substring, isListed: Bool, isWildcard: Bool)? {
        let starts = Self.labelStarts(of: host)
        guard !starts.isEmpty else { return nil }
        for (index, start) in starts.enumerated() where exceptions.contains(host[start...]) {
            // An exception names a registrable domain: its suffix is the rule minus its first label.
            return (index + 1 < starts.count ? host[starts[index + 1]...] : host[start...], true, false)
        }
        for (index, start) in starts.enumerated() {
            let suffix = host[start...]
            if rules.contains(suffix) { return (suffix, true, false) }
            if index + 1 < starts.count, wildcards.contains(host[starts[index + 1]...]) { return (suffix, true, true) }
        }
        return (host[starts[starts.count - 1]...], false, false)
    }

    /// The public suffix plus one label (`example.co.uk` for `www.example.co.uk`); nil when the
    /// host is itself a public suffix (`co.uk`, `github.io`) or has an empty label.
    func registrableDomain(of host: String) -> Substring? {
        guard let suffix = publicSuffix(of: host), suffix.startIndex > host.startIndex else { return nil }
        let dot = host.index(before: suffix.startIndex)
        let start = host[..<dot].lastIndex(of: ".").map { host.index(after: $0) } ?? host.startIndex
        return host[start...]
    }

    /// Where each label starts, left to right; empty when a label is empty (`.com`, `a..b`, `a.`).
    private static func labelStarts(of host: String) -> [String.Index] {
        guard !host.isEmpty else { return [] }
        var starts = [host.startIndex]
        var index = host.startIndex
        while let dot = host[index...].firstIndex(of: ".") {
            let next = host.index(after: dot)
            guard dot != starts[starts.count - 1], next < host.endIndex else { return [] }
            starts.append(next)
            index = next
        }
        return starts
    }
}
