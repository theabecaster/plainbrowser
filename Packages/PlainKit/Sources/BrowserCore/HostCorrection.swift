import Foundation

/// What Plain does when an address the person typed or pasted names a site that can't be found
/// (`LoadFailure.notFound`): go to the site they almost certainly meant, offer the likely ones, or
/// search for what they typed. The rules, with no network and no model, so they run at once and
/// are tested on their own (docs/decisions.md, "An address that can't be found: correct, suggest
/// or search"). The shell checks that the candidates resolve before it uses them.
///
/// Never the wrong site: only a fix that keeps the typed name and changes an ending that can't
/// exist (`developer.apple.clm`), or a site the person has visited or saved, can open by itself.
/// Every other guess is a row the person taps.
public enum HostCorrection {
    /// How sure Plain is that a candidate is the site meant.
    public enum Confidence: Int, Comparable, Sendable {
        /// Offered on the "Did you mean" page.
        case suggest
        /// Opened by itself, with a note saying so.
        case go

        public static func < (lhs: Confidence, rhs: Confidence) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Why a host is a candidate.
    public enum Reason: Sendable, Equatable {
        /// The ending was mistyped (`.clm` for `.com`), or its dot was left out (`applecom`).
        case ending
        /// A site in the person's history or favorites, one key away.
        case visited
        /// A big site one key away (`FixedChoices.wellKnownSites`).
        case wellKnown
    }

    public struct Candidate: Sendable, Equatable {
        public var host: String
        public var confidence: Confidence
        public var reason: Reason

        public init(host: String, confidence: Confidence, reason: Reason) {
            self.host = host
            self.confidence = confidence
            self.reason = reason
        }
    }

    /// What to do once the candidates were checked.
    public enum Outcome: Sendable, Equatable {
        /// Open this host, with a note that Plain corrected the address.
        case go(String)
        /// Show the "Did you mean" page with these hosts, best first.
        case suggest([String])
        /// Nothing likely: search for what was typed, as Safari does.
        case search
        /// A private or local name: the error page, as before.
        case showError
    }

    // MARK: Which addresses

    /// Whether `url`'s host is one Plain may correct or search for: a web address with a dotted
    /// ASCII name under a public ending (`isPublicEnding`), no port, no user or password, not a
    /// private name (`FixedChoices.privateNameEndings`). Anything else keeps the error page: an
    /// intranet name under an ending of its own (`build.team`) must never reach the search engine,
    /// and a password never goes into a search or to another host.
    public static func isPublicName(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.port == nil, url.user == nil, url.password == nil, let host = normalizedHost(url)
        else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ isLabel($0) }), let last = labels.last,
              isPublicEnding(String(last))
        else { return false }
        return !FixedChoices.privateNameEndings.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// An ending the public internet uses: a country's two letters, one of the common generic
    /// ones (`FixedChoices.publicEndings`), or a known mistyping of one (`.clm`, `.co`).
    static func isPublicEnding(_ ending: String) -> Bool {
        (ending.count == 2 && ending.allSatisfy(\.isLetter)) || FixedChoices.publicEndings.contains(ending)
            || FixedChoices.mistypedEndings[ending] != nil || FixedChoices.maybeMistypedEndings[ending] != nil
    }

    /// The host, lowercased, without a trailing dot. Nil when there is none or it is not ASCII
    /// (an internationalized name is left to the error page and the search).
    public static func normalizedHost(_ url: URL) -> String? {
        guard var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty, host.allSatisfy(\.isASCII) else {
            return nil
        }
        if host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    private static func isLabel(_ label: Substring) -> Bool {
        !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-"
            && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    // MARK: Candidates

    /// The likely sites for `host`, best first, each once with its strongest reason. `known` is
    /// the person's visited and saved hosts (empty in a private tab: history is never read there).
    /// Hosts compare without `www.`; a candidate keeps the `www.` the person typed.
    public static func candidates(for host: String, known: Set<String> = []) -> [Candidate] {
        let host = host.lowercased()
        var found: [Candidate] = []
        func add(_ candidate: Candidate) {
            guard candidate.host != host, isValidHost(candidate.host) else { return }
            if let index = found.firstIndex(where: { $0.host == candidate.host }) {
                if candidate.confidence > found[index].confidence { found[index] = candidate }
            } else {
                found.append(candidate)
            }
        }
        for candidate in endingFixes(host) { add(candidate) }
        let (prefix, bare) = splitWWW(host)
        // The name before the ending: one key from a short one (`bbc.com`) is too many other names.
        let name = bare.split(separator: ".", omittingEmptySubsequences: false).dropLast().joined(separator: ".")
        if name.count >= FixedChoices.correctionMinimumLength {
            // Visited sites first: the person's own. Compared without `www.`, but the candidate is
            // the host exactly as visited, never one made from it (`www.customer.com` visited is
            // no reason to open `customer.com`).
            var visited: [String] = []
            for site in known {
                let site = site.lowercased()
                if site != host, isOneEdit(bare, splitWWW(site).bare) { visited.append(site) }
            }
            for site in visited.sorted() {
                add(Candidate(host: site, confidence: .go, reason: .visited))
            }
            for site in FixedChoices.wellKnownSites {
                guard let fixed = wellKnownFix(bare, site: site) else { continue }
                add(Candidate(host: prefix + fixed, confidence: .suggest, reason: .wellKnown))
            }
        }
        // Several sure answers that differ: none of them is sure.
        if Set(found.filter { $0.confidence == .go }.map(\.host)).count > 1 {
            found = found.map { Candidate(host: $0.host, confidence: .suggest, reason: $0.reason) }
        }
        // Stable: sure first, then in the order found (endings, visited, well known).
        return found.enumerated()
            .sorted { lhs, rhs in
                lhs.element.confidence != rhs.element.confidence
                    ? lhs.element.confidence > rhs.element.confidence : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// The host with its ending fixed: a mistyped one (`.clm`, sure), one that may be (`.co`), or
    /// a dot left out before it (`www.applecom`, offered). Every other label stays as typed.
    static func endingFixes(_ host: String) -> [Candidate] {
        var labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2, let last = labels.last else { return [] }
        var fixes: [Candidate] = []
        if let fixed = FixedChoices.mistypedEndings[last] {
            labels[labels.count - 1] = fixed
            fixes.append(Candidate(host: labels.joined(separator: "."), confidence: .go, reason: .ending))
        } else if let fixed = FixedChoices.maybeMistypedEndings[last] {
            labels[labels.count - 1] = fixed
            fixes.append(Candidate(host: labels.joined(separator: "."), confidence: .suggest, reason: .ending))
        } else {
            // `www.applecom`: the last label ends in a common ending with letters before it. Only
            // offered: where the name ends is a guess (`www.intercom` is not `inter.com`).
            for ending in ["com", "org", "net"] where last.count > ending.count + 1 && last.hasSuffix(ending) {
                let name = last.dropLast(ending.count)
                guard name.last != "-" else { continue }
                labels[labels.count - 1] = String(name)
                labels.append(ending)
                fixes.append(Candidate(host: labels.joined(separator: "."), confidence: .suggest, reason: .ending))
                break
            }
        }
        return fixes
    }

    /// `bare` with its end replaced by `site` when that end is one key from it
    /// (`developer.aple.com` and `apple.com` give `developer.apple.com`). Nil otherwise.
    static func wellKnownFix(_ bare: String, site: String) -> String? {
        let labels = bare.split(separator: ".", omittingEmptySubsequences: false)
        let count = site.split(separator: ".").count
        guard labels.count >= count else { return nil }
        let tail = labels.suffix(count).joined(separator: ".")
        guard tail != site, isOneEdit(tail, site) else { return nil }
        let head = labels.dropLast(count).joined(separator: ".")
        return head.isEmpty ? site : head + "." + site
    }

    private static func splitWWW(_ host: String) -> (prefix: String, bare: String) {
        host.hasPrefix("www.") ? ("www.", String(host.dropFirst(4))) : ("", host)
    }

    private static func isValidHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { isLabel($0) }
    }

    /// Exactly one edit apart: one character changed, added or removed, or two neighbours
    /// swapped (Damerau's distance of 1). Equal strings are not.
    public static func isOneEdit(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a != b, abs(a.count - b.count) <= 1 else { return false }
        var i = 0
        while i < min(a.count, b.count), a[i] == b[i] { i += 1 }
        if a.count == b.count {
            // Changed at i, or i and i + 1 swapped.
            if a[(i + 1)...] == b[(i + 1)...] { return true }
            return i + 1 < a.count && a[i] == b[i + 1] && a[i + 1] == b[i] && a[(i + 2)...] == b[(i + 2)...]
        }
        let (long, short) = a.count > b.count ? (a, b) : (b, a)
        return long[(i + 1)...] == short[i...]
    }

    // MARK: Outcome

    /// What to do, once the shell knows which candidates resolve. A sure candidate that resolves
    /// opens when it is the only one that does; any other set is offered. Nothing resolving means
    /// a search, unless the name is private (`isPublicName`), where the error page stays.
    public static func outcome(
        for candidates: [Candidate], resolving: Set<String>, isPublicName: Bool = true
    ) -> Outcome {
        guard isPublicName else { return .showError }
        let live = candidates.filter { resolving.contains($0.host) }
        guard let first = live.first else { return .search }
        if live.count == 1, first.confidence == .go { return .go(first.host) }
        return .suggest(Array(live.prefix(FixedChoices.didYouMeanMaxSuggestions).map(\.host)))
    }

    /// `url` with its host replaced, keeping the scheme, path, query and fragment.
    public static func url(_ url: URL, withHost host: String) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.host = host
        return components.url
    }
}
