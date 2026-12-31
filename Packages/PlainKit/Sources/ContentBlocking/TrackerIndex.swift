import BrowserCore
import Foundation
import os
import PerfSignposts

/// Which failed loads Plain's own rule lists blocked for certain (docs/decisions.md, "Privacy
/// Report"). WebKit reports nothing about what a content rule list blocked, so a page script
/// reports the loads that failed (`UserScripts.blockedLoads`), and this index, built from the same
/// lists, says which of them a rule blocked.
///
/// It is built to undercount, never to inflate:
/// - Only rules anchored at a host (`||host…`) whose trigger has no other condition than
///   third-party loads and resource types are known.
/// - A third-party rule counts only when the two hosts' last two labels differ, so they can't share
///   a registrable domain.
/// - A resource-type rule counts only when the page told the load's type.
/// - No count where an exception (`ignore-previous-rules`) could unblock the load; its load and
///   resource-type conditions are taken as met.
/// - No count for an address with a port, user info or a trailing dot, or for an `http:` load on an
///   `https:` page (mixed content WebKit may refuse by itself).
/// - No count for an address whose patterns take more work than `FixedChoices.blockedLoadMatchCalls`.
///
/// The caller also counts only while every blocking list is attached
/// (`ContentBlocker.countingToken(for:)`).
public final class TrackerIndex: Sendable {
    /// Exceptions from `tracker-exceptions.json`.
    struct Exception: Decodable, Sendable {
        let filter: String
        let host: String?
        let ifDomain: [String]?
        let unlessDomain: [String]?
    }

    /// A pre-lowercased WebKit `if-domain` / `unless-domain` entry.
    private struct DomainPattern: Sendable {
        let domain: String
        /// `".<domain>"` for wildcard entries (`*domain`), `nil` for exact entries (`domain`).
        let dotDomain: String?

        init(_ raw: String) {
            let lower = raw.lowercased()
            if lower.hasPrefix("*") {
                let suffix = String(lower.dropFirst())
                domain = suffix
                dotDomain = "." + suffix
            } else {
                domain = lower
                dotDomain = nil
            }
        }

        func matches(_ host: String) -> Bool {
            if let dotDomain {
                return host == domain || host.hasSuffix(dotDomain)
            }
            return host == domain
        }
    }

    /// The regex is compiled on first use (unless `matchesAll`).
    private struct PreparedException: Sendable {
        let id: Int
        let filter: String
        let matchesAll: Bool
        let ifDomain: [DomainPattern]?
        let unlessDomain: [DomainPattern]
    }

    /// Compiled once on demand: the regex, or `.invalid` where it didn't compile.
    private enum CompiledRegex: @unchecked Sendable {
        case compiled(NSRegularExpression)
        case invalid
    }

    private struct RegexCaches: Sendable {
        var exceptionRegexes: [Int: CompiledRegex] = [:]
        var ruleRegexes: [Int: CompiledRegex] = [:]
    }

    /// The prefix SafariConverterLib writes for `||host`.
    static let anchorPrefix = #"^[^:]+://+([^:/]+\.)?"#

    private let text: Data
    /// Where each rule line starts in `text` (header lines left out), in host order.
    private let lineStarts: [Int32]
    /// Each source list's name and hash, from the header.
    let sourceHashes: [String: String]
    private let exceptionsByHost: [String: [PreparedException]]
    /// Generic exceptions with no `ifDomain` restriction.
    private let genericExceptions: [PreparedException]
    /// By wildcard `ifDomain` (`*domain`, matching `domain` and subdomains).
    private let genericByWildcardPageDomain: [String: [PreparedException]]
    /// Generic exceptions indexed by exact `ifDomain` (`domain`, matching only `domain`).
    private let genericByExactPageDomain: [String: [PreparedException]]
    private let regexCaches = OSAllocatedUnfairLock(initialState: RegexCaches())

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

        var byHost: [String: [PreparedException]] = [:]
        var generic: [PreparedException] = []
        var byWildcardPage: [String: [PreparedException]] = [:]
        var byExactPage: [String: [PreparedException]] = [:]
        for (id, exception) in try JSONDecoder().decode([Exception].self, from: exceptions).enumerated() {
            let ifPatterns = exception.ifDomain?.map(DomainPattern.init)
            let unlessPatterns = exception.unlessDomain?.map(DomainPattern.init) ?? []
            let prepared = PreparedException(
                id: id,
                filter: exception.filter,
                matchesAll: exception.filter == ".*",
                ifDomain: ifPatterns,
                unlessDomain: unlessPatterns
            )
            if let host = exception.host {
                byHost[host, default: []].append(prepared)
            } else if let ifPatterns {
                for pattern in ifPatterns {
                    if pattern.dotDomain != nil {
                        byWildcardPage[pattern.domain, default: []].append(prepared)
                    } else {
                        byExactPage[pattern.domain, default: []].append(prepared)
                    }
                }
            } else {
                generic.append(prepared)
            }
        }
        exceptionsByHost = byHost
        genericExceptions = generic
        genericByWildcardPageDomain = byWildcardPage
        genericByExactPageDomain = byExactPage
    }

    /// The index bundled with the app.
    public static func bundled() throws -> TrackerIndex {
        guard let directory = RuleListManifest.bundledDirectory else { throw ContentBlockerError.missingResources }
        return try TrackerIndex(
            trackers: Data(contentsOf: directory.appendingPathComponent("trackers.txt"), options: .mappedIfSafe),
            exceptions: Data(contentsOf: directory.appendingPathComponent("tracker-exceptions.json"))
        )
    }

    /// Nil when Plain can't say for certain that a rule blocked `load`.
    public func tracker(for load: BlockedLoad, pageHost: String, pageIsSecure: Bool) -> BlockedTracker? {
        var calls = FixedChoices.blockedLoadMatchCalls
        return tracker(for: load, pageHost: pageHost, pageIsSecure: pageIsSecure, calls: &calls)
    }

    /// `calls`: what is left of the load's work, shared by every pattern tried on it.
    func tracker(for load: BlockedLoad, pageHost: String, pageIsSecure: Bool, calls: inout Int) -> BlockedTracker? {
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
                    // A pattern that doesn't compile can't be judged: not counted.
                    guard let regex = ruleRegex(for: rule, suffix: suffix) else { continue }
                    switch Self.match(regex, load.url, range, calls: &calls) {
                    case .found: name = suffix
                    case .none: break
                    // No match, and nothing left to rule out an exception with.
                    case .ranOut: return nil
                    }
                }
                if name != nil { break }
            }
        }
        guard let name else { return nil }
        guard !exceptionCouldApply(url: load.url, host: host, page: page, range: range, calls: &calls) else { return nil }
        return BlockedTracker(tracker: name, host: host)
    }

    private enum Match { case found, none, ranOut }

    /// Several `.*` in one pattern have no useful limit on a long address, so the work is counted and
    /// stopped.
    private static func match(_ regex: NSRegularExpression, _ url: String, _ range: NSRange, calls: inout Int) -> Match {
        // A pattern with no `^` is also reported once for each place it is tried from.
        var left = calls + (regex.pattern.hasPrefix("^") ? 0 : range.length)
        var outcome = Match.none
        regex.enumerateMatches(in: url, options: .reportProgress, range: range) { result, flags, stop in
            if result != nil {
                outcome = .found
            } else if flags.contains(.internalError) {
                outcome = .ranOut
            } else {
                left -= 1
                guard left < 0 else { return }
                outcome = .ranOut
            }
            stop.pointee = true
        }
        calls = min(calls, max(left, 0))
        return outcome
    }

    private func exceptionCouldApply(url: String, host: String, page: String, range: NSRange, calls: inout Int) -> Bool {
        for suffix in Self.suffixes(of: host) {
            if let candidates = exceptionsByHost[suffix] {
                for candidate in candidates where exceptionApplies(candidate, checkIfDomain: true, url: url, page: page, range: range, calls: &calls) {
                    return true
                }
            }
        }
        if let candidates = genericByExactPageDomain[page] {
            for candidate in candidates where exceptionApplies(candidate, checkIfDomain: false, url: url, page: page, range: range, calls: &calls) {
                return true
            }
        }
        if !genericByWildcardPageDomain.isEmpty {
            for suffix in Self.suffixes(of: page) {
                if let candidates = genericByWildcardPageDomain[suffix] {
                    for candidate in candidates where exceptionApplies(candidate, checkIfDomain: false, url: url, page: page, range: range, calls: &calls) {
                        return true
                    }
                }
            }
        }
        for candidate in genericExceptions where exceptionApplies(candidate, checkIfDomain: false, url: url, page: page, range: range, calls: &calls) {
            return true
        }
        return false
    }

    private func exceptionApplies(
        _ candidate: PreparedException, checkIfDomain: Bool, url: String, page: String, range: NSRange, calls: inout Int
    ) -> Bool {
        if checkIfDomain, let domains = candidate.ifDomain, !domains.contains(where: { $0.matches(page) }) {
            return false
        }
        if !candidate.unlessDomain.isEmpty, candidate.unlessDomain.contains(where: { $0.matches(page) }) {
            return false
        }
        if candidate.matchesAll { return true }
        switch exceptionRegex(for: candidate) {
        case .compiled(let regex):
            // One that ran out could apply.
            return Self.match(regex, url, range, calls: &calls) != .none
        case .invalid:
            // Where a pattern didn't compile, the exception is taken to apply, so nothing it could
            // cover is counted.
            return true
        }
    }

    private func exceptionRegex(for candidate: PreparedException) -> CompiledRegex {
        if let cached = regexCaches.withLock({ $0.exceptionRegexes[candidate.id] }) {
            return cached
        }
        let compiled: CompiledRegex = if let regex = try? NSRegularExpression(pattern: candidate.filter, options: [.caseInsensitive]) {
            .compiled(regex)
        } else {
            .invalid
        }
        return regexCaches.withLock { caches in
            if let existing = caches.exceptionRegexes[candidate.id] {
                return existing
            }
            caches.exceptionRegexes[candidate.id] = compiled
            return compiled
        }
    }

    var cachedRuleRegexCount: Int {
        regexCaches.withLock { $0.ruleRegexes.count }
    }

    private func ruleRegex(for rule: Rule, suffix: String) -> NSRegularExpression? {
        if let cached = regexCaches.withLock({ $0.ruleRegexes[rule.lineIndex] }) {
            switch cached {
            case .compiled(let regex): return regex
            case .invalid: return nil
            }
        }
        let pattern = Self.anchorPrefix + NSRegularExpression.escapedPattern(for: suffix) + rule.rest
        let compiled: CompiledRegex = if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            .compiled(regex)
        } else {
            .invalid
        }
        let stored = regexCaches.withLock { caches in
            if let existing = caches.ruleRegexes[rule.lineIndex] {
                return existing
            }
            if caches.ruleRegexes.count >= FixedChoices.trackerRuleRegexCacheLimit {
                caches.ruleRegexes.removeAll(keepingCapacity: true)
            }
            caches.ruleRegexes[rule.lineIndex] = compiled
            return compiled
        }
        switch stored {
        case .compiled(let regex): return regex
        case .invalid: return nil
        }
    }

    // MARK: Rules

    struct Rule {
        var lineIndex = -1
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
        var rule = Rule(lineIndex: index)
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

    /// A registrable domain has at least two labels under any public suffix list, so hosts that
    /// share one share their last two labels.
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

/// Off the main thread, loading the index on first use (never at launch).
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
