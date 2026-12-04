import BrowserCore
import Foundation
import os
import PerfSignposts

/// Which failed loads Plain's own rule lists blocked for certain: the Privacy Report's counting
/// (docs/decisions.md, "Privacy Report").
///
/// WebKit reports nothing about what a content rule list blocked (the notify action is private
/// API). So a page script reports the subresource loads that failed (`UserScripts.blockedLoads`),
/// and this index, built from the same compiled lists (`tools/blocklists`, `plain-tracker-index`),
/// says which of them a rule blocked. It is built to undercount, never to inflate:
/// - Only rules anchored at a host (`||host…`) whose trigger has no other condition than
///   third-party loads and resource types are known; a load only a domain-limited or generic
///   rule blocks is not counted.
/// - A third-party rule counts only when the two hosts can't share a registrable domain under any
///   public suffix list (their last two labels differ).
/// - A resource-type rule counts only when the page told the load's type.
/// - No count where an exception (`ignore-previous-rules`) could unblock the load: its url-filter
///   matches and its `if-domain` and `unless-domain` allow the page; its load and resource-type
///   conditions are taken as met.
/// - No count for an address with a port, user info or a trailing dot, or for an `http:` load on an
///   `https:` page (mixed content WebKit may refuse by itself).
///
/// The caller also counts only while every bundled blocking list is attached to the page's web
/// view (`ContentBlocker.countingToken(for:)`), so a counted load was one WebKit blocked.
public final class TrackerIndex: Sendable {
    /// Exceptions from `tracker-exceptions.json`.
    struct Exception: Decodable, Sendable {
        let filter: String
        let host: String?
        let ifDomain: [String]?
        let unlessDomain: [String]?
    }

    /// Compiled once: the regex, or nil where it didn't compile (then the exception is taken to
    /// apply, so nothing it could cover is counted).
    private struct CompiledException: @unchecked Sendable {
        let exception: Exception
        let regex: NSRegularExpression?
    }

    /// The prefix SafariConverterLib writes for `||host`.
    static let anchorPrefix = #"^[^:]+://+([^:/]+\.)?"#

    private let text: Data
    /// Where each rule line starts in `text` (header lines left out), in host order.
    private let lineStarts: [Int32]
    /// Each source list's name and hash, from the header.
    let sourceHashes: [String: String]
    private let exceptionsByHost: [String: [CompiledException]]
    private let genericExceptions: [CompiledException]

    /// Reads the index and its exceptions. Runs off the main thread: it reads about 2 MB.
    public init(trackers: Data, exceptions: Data) throws {
        text = trackers
        var starts: [Int32] = []
        var hashes: [String: String] = [:]
        starts.reserveCapacity(110_000)
        trackers.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start = 0
            let count = bytes.count
            while start < count {
                var end = start
                while end < count, bytes[end] != UInt8(ascii: "\n") { end += 1 }
                if end > start {
                    if bytes[start] == UInt8(ascii: "#") {
                        let line = String(decoding: bytes[start..<end], as: UTF8.self)
                        let parts = line.split(separator: " ")
                        if parts.count == 3, parts[1].hasPrefix(RuleListManifest.namePrefix) {
                            hashes[String(parts[1])] = String(parts[2])
                        }
                    } else {
                        starts.append(Int32(start))
                    }
                }
                start = end + 1
            }
        }
        lineStarts = starts
        sourceHashes = hashes

        var byHost: [String: [CompiledException]] = [:]
        var generic: [CompiledException] = []
        for exception in try JSONDecoder().decode([Exception].self, from: exceptions) {
            let regex = try? NSRegularExpression(pattern: exception.filter, options: [.caseInsensitive])
            let compiled = CompiledException(exception: exception, regex: regex)
            if let host = exception.host {
                byHost[host, default: []].append(compiled)
            } else {
                generic.append(compiled)
            }
        }
        exceptionsByHost = byHost
        genericExceptions = generic
    }

    /// The index bundled with the app.
    public static func bundled() throws -> TrackerIndex {
        guard let directory = RuleListManifest.bundledDirectory else { throw ContentBlockerError.missingResources }
        return try TrackerIndex(
            trackers: Data(contentsOf: directory.appendingPathComponent("trackers.txt"), options: .mappedIfSafe),
            exceptions: Data(contentsOf: directory.appendingPathComponent("tracker-exceptions.json"))
        )
    }

    /// The tracker a rule blocked `load` by, for a page at `pageHost`, or nil when Plain can't
    /// say for certain that one did.
    public func tracker(for load: BlockedLoad, pageHost: String, pageIsSecure: Bool) -> BlockedTracker? {
        guard let host = Self.host(of: load.url, pageIsSecure: pageIsSecure) else { return nil }
        // "example.com." is example.com's page: its exceptions apply (none missed by the dot).
        var page = pageHost.lowercased()
        while page.hasSuffix(".") { page.removeLast() }
        let url = load.url as NSString
        let range = NSRange(location: 0, length: url.length)
        // The shortest rule domain names the tracker: "doubleclick.net", not "ad.doubleclick.net".
        var name: String?
        for suffix in Self.suffixes(of: host).reversed() where name == nil {
            for rule in rules(forHost: suffix) where rule.applies(to: load, from: host, on: page) {
                if rule.rest.isEmpty {
                    name = suffix
                } else {
                    let pattern = Self.anchorPrefix + NSRegularExpression.escapedPattern(for: suffix) + rule.rest
                    // A pattern that doesn't compile can't be judged: not counted.
                    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                    if regex.firstMatch(in: load.url, range: range) != nil { name = suffix }
                }
                if name != nil { break }
            }
        }
        guard let name else { return nil }
        guard !exceptionCouldApply(url: load.url, host: host, page: page, range: range) else { return nil }
        return BlockedTracker(tracker: name, host: host)
    }

    private func exceptionCouldApply(url: String, host: String, page: String, range: NSRange) -> Bool {
        let candidates = Self.suffixes(of: host).flatMap { exceptionsByHost[$0] ?? [] } + genericExceptions
        for candidate in candidates {
            let exception = candidate.exception
            if let domains = exception.ifDomain, !domains.contains(where: { Self.domain($0, matches: page) }) { continue }
            if let domains = exception.unlessDomain, domains.contains(where: { Self.domain($0, matches: page) }) { continue }
            guard let regex = candidate.regex else { return true }
            if regex.firstMatch(in: url, range: range) != nil { return true }
        }
        return false
    }

    // MARK: Rules

    struct Rule {
        var thirdPartyOnly = false
        var resourceTypes: [Substring]?
        /// The url-filter after the anchored host; empty for `||host^` with no condition.
        var rest = ""

        func applies(to load: BlockedLoad, from host: String, on page: String) -> Bool {
            if thirdPartyOnly, !TrackerIndex.isCertainlyThirdParty(host, page) { return false }
            if let resourceTypes {
                guard let type = load.resourceType, resourceTypes.contains(where: { $0 == type }) else { return false }
            }
            return true
        }
    }

    /// The rule lines for exactly `host`.
    func rules(forHost host: String) -> [Rule] {
        let key = Array(host.utf8)
        return text.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Rule] in
            // The host of the line at `index`, compared with `key`.
            func compare(_ index: Int) -> Int {
                var position = Int(lineStarts[index])
                for byte in key {
                    guard position < bytes.count else { return -1 }
                    let other = bytes[position]
                    if other == UInt8(ascii: "\t") || other == UInt8(ascii: "\n") { return -1 }
                    if other != byte { return other < byte ? -1 : 1 }
                    position += 1
                }
                guard position < bytes.count else { return 0 }
                let next = bytes[position]
                return next == UInt8(ascii: "\t") || next == UInt8(ascii: "\n") ? 0 : 1
            }
            var low = 0
            var high = lineStarts.count
            while low < high {
                let middle = (low + high) / 2
                if compare(middle) < 0 { low = middle + 1 } else { high = middle }
            }
            var rules: [Rule] = []
            var index = low
            while index < lineStarts.count, compare(index) == 0 {
                rules.append(rule(at: index, hostLength: key.count, in: bytes))
                index += 1
            }
            return rules
        }
    }

    private func rule(at index: Int, hostLength: Int, in bytes: UnsafeRawBufferPointer) -> Rule {
        let start = Int(lineStarts[index]) + hostLength
        var end = start
        while end < bytes.count, bytes[end] != UInt8(ascii: "\n") { end += 1 }
        guard end > start else { return Rule() }
        // "\t<options>\t<rest>"
        let line = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
        let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        var rule = Rule()
        for option in (fields.first ?? "").split(separator: ";") {
            if option == "3p" {
                rule.thirdPartyOnly = true
            } else if option.hasPrefix("t=") {
                rule.resourceTypes = option.dropFirst(2).split(separator: ",")
            }
        }
        rule.rest = fields.count > 1 ? String(fields[1]) : ""
        // A line that is the bare `||host^` with conditions still has "[/:]" as its rest.
        if rule.rest == "[/:]" { rule.rest = "" }
        return rule
    }

    // MARK: Hosts

    /// The lowercased host of an `http(s)` address Plain can judge, nil otherwise.
    static func host(of url: String, pageIsSecure: Bool) -> String? {
        let lower = url.lowercased()
        let rest: Substring
        if lower.hasPrefix("https://") {
            rest = lower.dropFirst(8)
        } else if lower.hasPrefix("http://") {
            guard !pageIsSecure else { return nil }
            rest = lower.dropFirst(7)
        } else {
            return nil
        }
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains(":"),
              !authority.hasPrefix("["), !authority.hasSuffix("."), !authority.hasPrefix(".")
        else { return nil }
        return String(authority)
    }

    /// `host` and each parent domain, longest first: "a.b.com", "b.com", "com".
    static func suffixes(of host: String) -> [String] {
        var result = [host]
        var rest = Substring(host)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            result.append(String(rest))
        }
        return result
    }

    /// True only when `a` and `b` can't have the same registrable domain under any public suffix
    /// list: a registrable domain has at least two labels, so hosts that share one share their
    /// last two labels.
    static func isCertainlyThirdParty(_ a: String, _ b: String) -> Bool {
        lastTwoLabels(a) != lastTwoLabels(b)
    }

    private static func lastTwoLabels(_ host: String) -> Substring {
        // An IP address is its own site.
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return Substring(host) }
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return Substring(host) }
        let start = labels[labels.count - 2].startIndex
        return host[start...]
    }

    /// WebKit's `if-domain` matching: "*example.com" is the domain and its subdomains,
    /// "example.com" only itself.
    static func domain(_ entry: String, matches host: String) -> Bool {
        let entry = entry.lowercased()
        if entry.hasPrefix("*") {
            let domain = entry.dropFirst()
            return host == domain || host.hasSuffix("." + domain)
        }
        return host == entry
    }
}

/// Matches pages' failed loads off the main thread, loading the index on first use (never at
/// launch). The app's `TrackerJudging`.
public actor TrackerJudge: TrackerJudging {
    private var index: TrackerIndex?
    private var failed = false
    private let load: @Sendable () throws -> TrackerIndex
    private let logger = Logger(subsystem: Signposts.subsystem, category: "contentBlocking")

    public init(load: @escaping @Sendable () throws -> TrackerIndex = { try TrackerIndex.bundled() }) {
        self.load = load
    }

    public func trackers(in loads: [BlockedLoad], pageHost: String, pageIsSecure: Bool) async -> [BlockedTracker] {
        let signpost = Signposts.signposter.beginInterval(Signposts.trackerMatch)
        defer { Signposts.signposter.endInterval(Signposts.trackerMatch, signpost) }
        if index == nil, !failed {
            do {
                index = try load()
            } catch {
                failed = true
                logger.error("Tracker index failed to load: \(error)")
            }
        }
        guard let index else { return [] }
        return loads.compactMap { index.tracker(for: $0, pageHost: pageHost, pageIsSecure: pageIsSecure) }
    }
}
