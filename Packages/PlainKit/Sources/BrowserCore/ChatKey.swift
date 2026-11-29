import CryptoKit
import Foundation

// Site chat's keys and eligibility (docs/research/site-chat.md, section 6), built to the wire
// contract's "Keys" (docs/research/site-chat-api.md). Pure rules: the shell passes the page's
// final URL and what it knows about the page; nothing here reads a web view or the network.

/// Which threads a page can have. The UI shows no reason; the tests check each one.
public enum ChatEligibility: Sendable, Equatable {
    /// No chat at all: no Chat row, no request.
    case none(ChatNoThreadReason)
    /// The site's thread, but no thread for this page.
    case siteOnly(ChatSiteOnlyReason)
    /// The site's thread and this page's.
    case siteAndPage

    public var allowsSiteThread: Bool {
        if case .none = self { return false }
        return true
    }

    public var allowsPageThread: Bool { self == .siteAndPage }
}

/// Why a page has no chat at all.
public enum ChatNoThreadReason: Sendable, Equatable {
    /// A private tab: no row, no request, no cache.
    case privateTab
    /// The site asked for no chat (`<meta name="plain-chat" content="off">`).
    case siteOptedOut
    /// Not http or https.
    case notWeb
    /// The address carries a user name or password.
    case credentials
    /// A host a site key cannot be made from: empty, an empty label, or characters outside
    /// letters, digits and hyphens.
    case invalidHost
    /// An IP address, IPv4 or IPv6, public or private.
    case ipAddress
    /// `localhost`, `.local`, `.lan`, `.internal`, `.home.arpa`, a tailnet (`FixedChoices.chatLocalHostSuffixes`).
    case localNetwork
    /// One label (`intranet`): only a local network resolves it.
    case singleLabel
    /// A port that is not the scheme's default: a development or self-hosted server.
    case port
}

/// Why a page gets the site's thread but none of its own.
public enum ChatSiteOnlyReason: Sendable, Equatable {
    /// The site's front page: its thread is the site's.
    case siteHome
    /// Signing in, an account, mail, a cart, payment or admin (`FixedChoices.chatPrivatePathSegments`).
    case privatePath
    /// Search results.
    case searchResults
    /// A query parameter that carries a secret (`FixedChoices.chatSecretParameterWords`).
    case secretParameter
    /// A path segment that looks like a random token: a private share link.
    case secretSegment
    /// The page has a password field.
    case passwordField
    /// The page key is longer than `FixedChoices.chatMaxPathKeyBytes`.
    case tooLong
}

/// What the caller knows about the page beyond its address.
public struct ChatPageFacts: Sendable, Equatable {
    /// The page is in a private tab.
    public var isPrivate: Bool
    /// The page carries `<meta name="plain-chat" content="off">`, or the server said the site
    /// is blocked.
    public var siteOptedOut: Bool
    /// The page has a password field.
    public var hasPasswordField: Bool

    public init(isPrivate: Bool = false, siteOptedOut: Bool = false, hasPasswordField: Bool = false) {
        self.isPrivate = isPrivate
        self.siteOptedOut = siteOptedOut
        self.hasPasswordField = hasPasswordField
    }
}

/// A page's thread keys, as the server knows them.
public struct ChatKeys: Sendable, Equatable {
    /// The site key: `nytimes.com`, `alice.github.io`, `github.com/owner/repo`.
    public let site: String
    /// The page key (`/2026/11/29/story`, `/watch?v=abc`); nil when the page has no thread of
    /// its own, and then `eligibility` says why.
    public let pathKey: String?
    /// `.siteAndPage` with a page key, `.siteOnly` without.
    public let eligibility: ChatEligibility

    /// The site thread's hash (its page key is empty).
    public var siteHash: String { ChatKey.urlHash(site: site, pathKey: "") }
    /// The page thread's hash, looked up in the site answer's `pageHashes`.
    public var pageHash: String? { pathKey.map { ChatKey.urlHash(site: site, pathKey: $0) } }
}

/// Site and page keys for chat, and which threads a page may have.
public enum ChatKey {
    /// Which threads the page may have, from its address and the facts the caller supplies.
    /// Cheap and synchronous (no Public Suffix List), so the page sheet can decide its Chat row
    /// on the main thread. It is final for `.none`; `keys(for:)` can still narrow a page to
    /// `.siteOnly(.siteHome)` or `.siteOnly(.tooLong)`, which need the site key.
    public static func eligibility(of url: URL, facts: ChatPageFacts = ChatPageFacts()) -> ChatEligibility {
        switch ChatAddress.parse(url) {
        case .refused(let reason): return .none(noThreadReason(facts) ?? reason)
        case .address(let address):
            if let reason = noThreadReason(facts) { return .none(reason) }
            if facts.hasPasswordField { return .siteOnly(.passwordField) }
            if let reason = address.siteOnlyReason { return .siteOnly(reason) }
            return .siteAndPage
        }
    }

    /// The page's keys, or nil when it may have no thread. `canonical` is the page's
    /// `rel=canonical`; it names the page instead of the address only when it is on the same site
    /// and is not the front page for a deeper page, and only when the address itself may have a
    /// page thread. The first call builds the Public Suffix List (a few milliseconds), so this
    /// always runs off the main thread.
    @concurrent
    public static func keys(for url: URL, canonical: URL? = nil, facts: ChatPageFacts = ChatPageFacts()) async -> ChatKeys? {
        let allowed = eligibility(of: url, facts: facts)
        guard allowed.allowsSiteThread, case .address(let address) = ChatAddress.parse(url) else { return nil }
        let site = address.site(suffixes: .shared)
        guard allowed == .siteAndPage else { return ChatKeys(site: site.key, pathKey: nil, eligibility: allowed) }

        var pathKey = address.pathKey(in: site)
        if let canonical, case .address(let named) = ChatAddress.parse(canonical), named.siteOnlyReason == nil {
            let namedSite = named.site(suffixes: .shared)
            let namedKey = named.pathKey(in: namedSite)
            if namedSite.key == site.key, !(namedKey.isEmpty && !pathKey.isEmpty) { pathKey = namedKey }
        }
        if pathKey.isEmpty { return ChatKeys(site: site.key, pathKey: nil, eligibility: .siteOnly(.siteHome)) }
        if pathKey.utf8.count > FixedChoices.chatMaxPathKeyBytes {
            return ChatKeys(site: site.key, pathKey: nil, eligibility: .siteOnly(.tooLong))
        }
        return ChatKeys(site: site.key, pathKey: pathKey, eligibility: .siteAndPage)
    }

    /// The thread's hash: lowercase hex of SHA-256 over the UTF-8 of `site + "\n" + pathKey`.
    public static func urlHash(site: String, pathKey: String) -> String {
        let digest = SHA256.hash(data: Data((site + "\n" + pathKey).utf8))
        return digest.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }

    /// The facts that rule chat out, first match wins.
    private static func noThreadReason(_ facts: ChatPageFacts) -> ChatNoThreadReason? {
        if facts.isPrivate { return .privateTab }
        if facts.siteOptedOut { return .siteOptedOut }
        return nil
    }
}

/// A web address in the form chat keys it: the AMP or short-link copy unwrapped, the host
/// lowercased, checked and stripped of same-site prefixes, the path's percent-encoding in one form.
struct ChatAddress: Sendable {
    /// Lowercase ASCII, no trailing dot, same-site prefixes stripped and aliases applied.
    let host: String
    /// The path in one percent-encoding (unreserved characters decoded, other escapes in capital
    /// hex, Unicode NFC), trailing slashes and an AMP `/amp` ending dropped; "" for the root.
    let path: String
    /// The query's parameters as written, in their order (each normalised like the path).
    let query: [(name: String, value: String?)]
    /// The fragment when it is a hash route (`#/inbox`, `#!/post/1`), normalised; else nil.
    let route: String?

    /// The site a page belongs to: its key and, for a path-based site, how many leading path
    /// segments the key took.
    struct Site: Equatable {
        let key: String
        let host: String
        let pathSegments: Int
    }

    /// An address chat can key, or why it cannot.
    enum Parsed {
        case address(ChatAddress)
        case refused(ChatNoThreadReason)
    }

    static func parse(_ url: URL) -> Parsed {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .refused(.notWeb) }
        let url = unwrapped(url) ?? url
        guard url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil else { return .refused(.credentials) }
        // `host(percentEncoded: false)` gives an internationalised host in punycode.
        guard var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return .refused(.invalidHost) }
        if host.contains(":") { return .refused(.ipAddress) }
        if host.hasSuffix(".") { host.removeLast() }
        guard isValidHost(host) else { return .refused(.invalidHost) }
        if isIPv4(host) { return .refused(.ipAddress) }
        if FixedChoices.chatLocalHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return .refused(.localNetwork)
        }
        guard host.contains(".") else { return .refused(.singleLabel) }
        if let port = url.port, port != (url.scheme?.lowercased() == "http" ? 80 : 443) { return .refused(.port) }

        var path = PercentEncoding.normalized(url.path(percentEncoded: true)[...], literal: PercentEncoding.pathLiteral)
        while path.hasSuffix("/") { path.removeLast() }
        if path == "/amp" || path.hasSuffix("/amp") { path.removeLast(4) }
        let query = (url.query(percentEncoded: true) ?? "").split(separator: "&").map { item in
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = PercentEncoding.normalized(parts[0], literal: PercentEncoding.queryLiteral)
            return (name: name, value: parts.count > 1 ? PercentEncoding.normalized(parts[1], literal: PercentEncoding.queryLiteral) : nil)
        }
        return .address(ChatAddress(host: sameSiteHost(host), path: path, query: query, route: hashRoute(url.fragment(percentEncoded: true))))
    }

    // MARK: Site and page keys

    /// The site key. A path-based platform's site is its leading path segments
    /// (`github.com/owner/repo`); a hosted platform's is the subdomain (`alice.substack.com`);
    /// everything else is the registrable domain, or the host itself when it is a public suffix.
    func site(suffixes: PublicSuffixList) -> Site {
        if let pattern = FixedChoices.chatPathSites[host], let names = pathSiteNames(pattern) {
            return Site(key: ([host] + names).joined(separator: "/"), host: host, pathSegments: names.count)
        }
        if let platform = FixedChoices.chatSubdomainSites.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
            let owner = host.dropLast(platform.count).split(separator: ".").last
            let siteHost = owner.map { "\($0).\(platform)" } ?? platform
            return Site(key: siteHost, host: siteHost, pathSegments: 0)
        }
        let domain = suffixes.registrableDomain(of: host).map(String.init) ?? host
        return Site(key: domain, host: domain, pathSegments: 0)
    }

    /// The page key within `site`: the path after the site's own segments, the identity
    /// parameters in name order, and a hash route. A page on a subdomain of the site keeps its
    /// host, written as a network-path reference (`//news.ycombinator.com/item?id=1`), so the
    /// same path on two subdomains is two pages. "" is the site's front page.
    func pathKey(in site: Site) -> String {
        var key = site.host == host ? "" : "//" + host
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        let body = segments.count > site.pathSegments + 1 ? "/" + segments[(site.pathSegments + 1)...].joined(separator: "/") : ""
        let kept = FixedChoices.chatIdentityParameters.first { host == $0.key || host.hasSuffix("." + $0.key) }?.value ?? []
        let parameters = query.enumerated()
            .filter { kept.contains($0.element.name) }
            .sorted { ($0.element.name, $0.offset) < ($1.element.name, $1.offset) }
            .map { item in item.element.value.map { item.element.name + "=" + $0 } ?? item.element.name }
        // A query or route on the front page still hangs off a path: `/?id=5`, `/#/inbox`.
        key += body.isEmpty && (!parameters.isEmpty || route != nil) ? "/" : body
        if !parameters.isEmpty { key += "?" + parameters.joined(separator: "&") }
        if let route { key += "#" + route }
        return key
    }

    /// The names a path-based platform's site takes from the path, lowercased; nil when the path
    /// does not start with them or a name falls outside the contract's characters.
    private func pathSiteNames(_ pattern: [String]) -> [String]? {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard segments.count >= pattern.count else { return nil }
        var names: [String] = []
        for (segment, rule) in zip(segments, pattern) {
            let name = segment.lowercased()
            guard (1...100).contains(name.utf8.count), name.utf8.allSatisfy(Self.isSiteNameByte) else { return nil }
            switch rule {
            case "*": break
            case "@*": guard name.hasPrefix("@"), name.count > 1 else { return nil }
            default: guard name == rule else { return nil }
            }
            names.append(name)
        }
        if host == "github.com", FixedChoices.chatGitHubSections.contains(names[0]) { return nil }
        return names
    }

    // MARK: Site-only rules

    /// Why this address gets the site's thread only, from the address alone; nil when it may
    /// have a page thread.
    var siteOnlyReason: ChatSiteOnlyReason? {
        let segments = (path + "/" + (route ?? "")).split(separator: "/").map { segment in
            (segment.removingPercentEncoding ?? String(segment))
        }
        let names = Set(query.map { ($0.name.removingPercentEncoding ?? $0.name).lowercased() })
        let words = segments.map { segment in
            let lowered = segment.lowercased()
            return lowered.firstIndex(of: ".").map { String(lowered[..<$0]) } ?? lowered
        }
        if words.contains(where: FixedChoices.chatPrivatePathSegments.contains) { return .privatePath }
        if words.contains(where: FixedChoices.chatSearchPathSegments.contains)
            || !names.isDisjoint(with: FixedChoices.chatSearchParameters) {
            return .searchResults
        }
        if query.contains(where: { Self.isSecretParameter(($0.name.removingPercentEncoding ?? $0.name)) }) { return .secretParameter }
        if segments.contains(where: Self.isSecretSegment) { return .secretSegment }
        return nil
    }

    /// A parameter name with a secret word in it (`token`, `access_token`, `X-Amz-Signature`,
    /// `apiKey`, `sessionid`).
    static func isSecretParameter(_ name: String) -> Bool {
        var words: [String] = []
        var word = ""
        var previousIsLower = false
        for character in name {
            if !character.isLetter && !character.isNumber {
                words.append(word)
                word = ""
                previousIsLower = false
                continue
            }
            if character.isUppercase, previousIsLower {
                words.append(word)
                word = ""
            }
            word.append(character)
            previousIsLower = character.isLowercase || character.isNumber
        }
        words.append(word)
        return words.contains { word in
            let lowered = word.lowercased()
            let stem = lowered.hasSuffix("id") ? String(lowered.dropLast(2)) : lowered
            return FixedChoices.chatSecretParameterWords.contains(lowered) || FixedChoices.chatSecretParameterWords.contains(stem)
        }
    }

    /// A path segment holding a random token: a UUID, or a run of letters and digits at least
    /// `chatSecretRunLength` long, with both, that switches class as random text does.
    static func isSecretSegment(_ segment: String) -> Bool {
        if isUUID(segment) { return true }
        return segment.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == "~" }).contains { run in
            let bytes = Array(run.utf8)
            guard bytes.count >= FixedChoices.chatSecretRunLength,
                  bytes.allSatisfy({ isASCIILetter($0) || isASCIIDigit($0) || $0 == UInt8(ascii: "_") }),
                  bytes.contains(where: isASCIILetter), bytes.contains(where: isASCIIDigit) else { return false }
            var pairs = 0
            var switches = 0
            for (a, b) in zip(bytes, bytes.dropFirst()) where a != UInt8(ascii: "_") && b != UInt8(ascii: "_") {
                pairs += 1
                if characterClass(a) != characterClass(b) { switches += 1 }
            }
            return pairs > 0 && Double(switches) / Double(pairs) >= FixedChoices.chatSecretRunMixing
        }
    }

    // MARK: Hosts

    /// One copy of a page that lives at another address: Google's and the AMP Project's AMP
    /// caches (`google.com/amp/s/example.com/story`) and YouTube's short links
    /// (`youtu.be/<id>`). nil when the address is the page itself.
    private static func unwrapped(_ url: URL) -> URL? {
        guard let host = url.host(percentEncoded: false)?.lowercased() else { return nil }
        let path = url.path(percentEncoded: true)
        let rest = (url.query(percentEncoded: true).map { "?" + $0 } ?? "") + (url.fragment(percentEncoded: true).map { "#" + $0 } ?? "")
        func inner(_ prefix: String) -> URL? {
            guard path.hasPrefix(prefix) else { return nil }
            let target = path.dropFirst(prefix.count)
            if target.hasPrefix("s/") { return URL(string: "https://" + target.dropFirst(2) + rest) }
            return URL(string: "http://" + target + rest)
        }
        if host == "google.com" || host == "www.google.com" { return inner("/amp/") }
        if host.hasSuffix(".cdn.ampproject.org") { return inner("/c/") }
        if host == "youtu.be" {
            let id = path.dropFirst()
            guard !id.isEmpty, !id.contains("/") else { return nil }
            return URL(string: "https://youtube.com/watch?v=" + id)
        }
        return nil
    }

    /// The host without the prefixes that serve the same pages (`www.`, `m.`, `mobile.`,
    /// `amp.`), never down to one label, then its alias.
    private static func sameSiteHost(_ host: String) -> String {
        var host = host
        while let prefix = FixedChoices.chatSameSiteHostPrefixes.first(where: { host.hasPrefix($0) }),
              host.dropFirst(prefix.count).contains(".") {
            host.removeFirst(prefix.count)
        }
        return FixedChoices.chatHostAliases[host] ?? host
    }

    /// A DNS name in ASCII: at most 253 bytes, labels of 1 to 63 letters, digits and hyphens.
    private static func isValidHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253 else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count)
                && label.utf8.allSatisfy { isASCIILetter($0) || isASCIIDigit($0) || $0 == UInt8(ascii: "-") }
        }
    }

    /// An IPv4 address in any of the forms resolvers accept (`10.0.0.1`, `0x7f.1`): no top-level
    /// domain is numeric, so a numeric last label means an address.
    private static func isIPv4(_ host: String) -> Bool {
        guard let last = host.split(separator: ".").last else { return false }
        return last.utf8.allSatisfy(isASCIIDigit) || (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit))
    }

    /// The fragment as a hash route, or nil: only `#/...` and `#!...` name a page; `#/` and `#!`
    /// alone are the root, which is no route.
    private static func hashRoute(_ fragment: String?) -> String? {
        guard let fragment, fragment.hasPrefix("/") || fragment.hasPrefix("!") else { return nil }
        var route = PercentEncoding.normalized(fragment[...], literal: PercentEncoding.fragmentLiteral)
        while route.hasSuffix("/") { route.removeLast() }
        return route == "" || route == "!" ? nil : route
    }

    private static func isUUID(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        return groups.map(\.count) == [8, 4, 4, 4, 12] && groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// The contract's characters for a path-based site's names, lowercase.
    private static func isSiteNameByte(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || isASCIIDigit(byte) || "._~@-".utf8.contains(byte)
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

    /// 0 digit, 1 lowercase, 2 uppercase.
    private static func characterClass(_ byte: UInt8) -> Int {
        isASCIIDigit(byte) ? 0 : (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) ? 1 : 2
    }
}

/// Percent-encoding in one form, so two spellings of an address give one key: unreserved
/// characters decoded, every other escape in capital hex (a reserved character that was escaped,
/// like `%2F`, stays escaped: it is not the same as the bare one), Unicode in NFC and escaped as
/// UTF-8, and characters that must be escaped escaped.
enum PercentEncoding {
    /// Left bare in a path: unreserved, sub-delims, `:`, `@` and `/` (RFC 3986, 3.3).
    static let pathLiteral = literalSet("!$&'()*+,;=:@/")
    /// Left bare in a query name or value; `&` and `=` are the separators, so they stay escaped.
    static let queryLiteral = literalSet("!$'()*+,;:@/?")
    /// Left bare in a fragment (RFC 3986, 3.5).
    static let fragmentLiteral = literalSet("!$&'()*+,;=:@/?")

    static func normalized(_ text: Substring, literal: Set<UInt8>) -> String {
        let bytes = Array(text.utf8)
        var output = ""
        output.reserveCapacity(bytes.count)
        // Decoded text waiting for NFC: what lies between two escapes that stay escaped.
        var pending: [UInt8] = []
        func flush() {
            guard !pending.isEmpty else { return }
            let text = String(validating: pending, as: UTF8.self).map { Array($0.precomposedStringWithCanonicalMapping.utf8) }
            for byte in text ?? pending { append(byte) }
            pending.removeAll(keepingCapacity: true)
        }
        func append(_ byte: UInt8) {
            if byte < 0x80, literal.contains(byte) { output.unicodeScalars.append(Unicode.Scalar(byte)) } else { escape(byte) }
        }
        func escape(_ byte: UInt8) {
            let digits = Array("0123456789ABCDEF".utf8)
            output.unicodeScalars.append("%")
            output.unicodeScalars.append(Unicode.Scalar(digits[Int(byte >> 4)]))
            output.unicodeScalars.append(Unicode.Scalar(digits[Int(byte & 0x0F)]))
        }
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%"), index + 2 < bytes.count, let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                let decoded = high << 4 | low
                if decoded >= 0x80 || unreserved.contains(decoded) {
                    pending.append(decoded)
                } else {
                    flush()
                    escape(decoded)
                }
                index += 3
            } else {
                pending.append(byte)
                index += 1
            }
        }
        flush()
        return output
    }

    /// RFC 3986's unreserved characters: letters, digits, `-`, `.`, `_`, `~`.
    private static let unreserved: Set<UInt8> = {
        var set = Set("-._~".utf8)
        set.formUnion(UInt8(ascii: "a")...UInt8(ascii: "z"))
        set.formUnion(UInt8(ascii: "A")...UInt8(ascii: "Z"))
        set.formUnion(UInt8(ascii: "0")...UInt8(ascii: "9"))
        return set
    }()

    private static func literalSet(_ extra: String) -> Set<UInt8> { unreserved.union(extra.utf8) }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
