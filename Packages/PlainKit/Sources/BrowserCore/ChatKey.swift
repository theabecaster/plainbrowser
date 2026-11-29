import CryptoKit
import Foundation

// Site chat's keys and eligibility (docs/research/site-chat.md, section 6), built to the wire
// contract's "Keys" (docs/research/site-chat-api.md). Pure rules: the shell passes the page's
// final URL and what it knows about the page; nothing here reads a web view or the network.
//
// These rules decide which addresses become public, so when in doubt a page gets the site's
// thread only. They are heuristics and cannot prove an address safe: a short or word-like secret
// can pass them. So before a page thread is started, the UI also shows the address that will
// become public.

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
    /// A host a site key cannot be made from: empty, too long, an empty label, or characters
    /// outside letters, digits and hyphens.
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
    /// A document, file or meeting share link (`FixedChoices.chatShareLinkRoutes`).
    case shareLink
    /// Signing in, an account, mail, a cart, payment or admin (`FixedChoices.chatPrivatePathSegments`).
    case privatePath
    /// Search results.
    case searchResults
    /// A query, matrix or hash-route parameter whose name or value carries a secret.
    case secretParameter
    /// A path segment that reads as an opaque token: a private share link.
    case secretSegment
    /// A path starting with `//`, which page keys use for a subdomain's host.
    case ambiguousPath
    /// The page has a password field.
    case passwordField
    /// The address is longer than `FixedChoices.chatMaxAddressBytes`, or its page key longer
    /// than `FixedChoices.chatMaxPathKeyBytes`.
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
    /// The page key (`/2026/11/29/story`, `/watch?v=abc`, `//docs.example.com/intro`); nil when
    /// the page has no thread of its own, and then `eligibility` says why.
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
    /// Whether chat is ruled out before the address is read: the caller's facts and the scheme
    /// only, so the page sheet can decide on the main thread whether a Chat row can exist. nil
    /// means it may; `eligibility(of:)` or `keys(for:)` gives the answer, off the main thread.
    public static func quickRefusal(for url: URL, facts: ChatPageFacts = ChatPageFacts()) -> ChatNoThreadReason? {
        if let reason = callerRefusal(facts) { return reason }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .notWeb }
        return nil
    }

    /// Which threads the page may have. Reads the address once, off the main thread.
    @concurrent
    public static func eligibility(
        of url: URL, canonical: URL? = nil, facts: ChatPageFacts = ChatPageFacts()
    ) async -> ChatEligibility {
        switch resolve(url, canonical: canonical, facts: facts) {
        case .refused(let reason): .none(reason)
        case .keys(let keys): keys.eligibility
        }
    }

    /// The page's keys, or nil when it may have no thread. `canonical` is the page's
    /// `rel=canonical`; it names the page instead of the address only when it is on the same
    /// site, may have a page thread itself, and is not the front page for a deeper page, and only
    /// when the address itself may have a page thread. The first call builds the Public Suffix
    /// List (a few milliseconds); like every call it runs off the main thread.
    @concurrent
    public static func keys(for url: URL, canonical: URL? = nil, facts: ChatPageFacts = ChatPageFacts()) async -> ChatKeys? {
        if case .keys(let keys) = resolve(url, canonical: canonical, facts: facts) { return keys }
        return nil
    }

    /// The thread's hash: lowercase hex of SHA-256 over the UTF-8 of `site + "\n" + pathKey`.
    public static func urlHash(site: String, pathKey: String) -> String {
        let digest = SHA256.hash(data: Data((site + "\n" + pathKey).utf8))
        return digest.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }

    /// Either the keys or why there are none.
    enum Resolution {
        case keys(ChatKeys)
        case refused(ChatNoThreadReason)
    }

    /// The whole answer, synchronously, for `eligibility` and `keys` (and the benchmarks).
    static func resolve(
        _ url: URL, canonical: URL?, facts: ChatPageFacts, suffixes: PublicSuffixList = .shared
    ) -> Resolution {
        if let reason = callerRefusal(facts) { return .refused(reason) }
        let address: ChatAddress
        switch ChatAddress.read(url, suffixes: suffixes) {
        case .refused(let reason): return .refused(reason)
        case .address(let read): address = read
        }
        let site = address.site.key
        if facts.hasPasswordField, address.siteOnly != .tooLong { return .keys(ChatKeys(site: site, pathKey: nil, eligibility: .siteOnly(.passwordField))) }
        if let reason = address.siteOnly { return .keys(ChatKeys(site: site, pathKey: nil, eligibility: .siteOnly(reason))) }

        var page = address
        if let canonical, case .address(let named) = ChatAddress.read(canonical, suffixes: suffixes), named.siteOnly == nil,
           named.site == address.site, !(named.isFrontOfHost && !address.isFrontOfHost) {
            page = named
        }
        let pathKey = page.pathKey
        if pathKey.isEmpty { return .keys(ChatKeys(site: site, pathKey: nil, eligibility: .siteOnly(.siteHome))) }
        if pathKey.utf8.count > FixedChoices.chatMaxPathKeyBytes {
            return .keys(ChatKeys(site: site, pathKey: nil, eligibility: .siteOnly(.tooLong)))
        }
        return .keys(ChatKeys(site: site, pathKey: pathKey, eligibility: .siteAndPage))
    }

    /// The facts that rule chat out, first match wins.
    private static func callerRefusal(_ facts: ChatPageFacts) -> ChatNoThreadReason? {
        if facts.isPrivate { return .privateTab }
        if facts.siteOptedOut { return .siteOptedOut }
        return nil
    }
}

/// A web address read the way chat keys it. The original address is checked first (scheme,
/// credentials, port, host, length, then every safety rule); an AMP cache or short link is then
/// unwrapped and its destination checked the same way, keeping the stricter answer.
struct ChatAddress: Sendable {
    /// The site a page belongs to.
    struct Site: Sendable, Equatable {
        /// The site key.
        let key: String
        /// The host the key names (its part before any `/`).
        let host: String
    }

    let site: Site
    /// Lowercase ASCII, no trailing dot, same-site labels above the site's own host stripped,
    /// aliases applied.
    let host: String
    /// The path after the site's own segments, in one percent-encoding, trailing slashes and a
    /// site's AMP ending dropped; "" for the front.
    let path: String
    /// The identity parameters kept, `name=value`, in name order.
    let parameters: [String]
    /// The hash route's path (`/inbox`, `!/post/1`), normalised; nil without one.
    let route: String?
    /// Why the address may not have a page thread; nil when it may.
    let siteOnly: ChatSiteOnlyReason?

    enum Read {
        case address(ChatAddress)
        case refused(ChatNoThreadReason)
    }

    /// The page key: a subdomain's host as a network-path reference (`//docs.example.com`), then
    /// the path, the identity parameters and the route. "" is the site's front page.
    var pathKey: String {
        let prefix = host == site.host ? "" : "//" + host
        var body = path
        if body.isEmpty, !parameters.isEmpty || route != nil { body = "/" }
        if !parameters.isEmpty { body += "?" + parameters.joined(separator: "&") }
        if let route { body += "#" + route }
        return prefix + body
    }

    /// The front page of its host: no path, identity parameters or route, whatever the host.
    var isFrontOfHost: Bool { path.isEmpty && parameters.isEmpty && route == nil }

    static func read(_ url: URL, suffixes: PublicSuffixList, unwrapping: Bool = true) -> Read {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .refused(.notWeb) }
        guard url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil else { return .refused(.credentials) }
        if let port = url.port, port != (scheme == "http" ? 80 : 443) { return .refused(.port) }
        let host: String
        switch ChatHost.validate(url) {
        case .refused(let reason): return .refused(reason)
        case .host(let valid): host = valid
        }
        let hostSite = ChatHost.site(of: host, suffixes: suffixes)

        // Past the cap nothing but the host is read: the site's thread, keyed by the domain.
        if url.absoluteString.utf8.count > FixedChoices.chatMaxAddressBytes {
            return .address(ChatAddress(site: hostSite.site, host: hostSite.host, path: "", parameters: [], route: nil, siteOnly: .tooLong))
        }
        let view = SafetyView(url)
        let unsafe = view.siteOnlyReason(host: host)

        if unwrapping, let destination = ChatRewrite.destination(of: url, host: host) {
            switch read(destination, suffixes: suffixes, unwrapping: false) {
            case .refused(let reason): return .refused(reason)
            case .address(let inner):
                return .address(ChatAddress(
                    site: inner.site, host: inner.host, path: inner.path, parameters: inner.parameters, route: inner.route,
                    siteOnly: unsafe ?? inner.siteOnly
                ))
            }
        }

        let fullPath = PercentEncoding.normalized(url.path(percentEncoded: true)[...], literal: PercentEncoding.pathLiteral)
        // A path-based platform's names, only when every name is safe to publish.
        var site = hostSite.site
        var path = fullPath
        if hostSite.host == hostSite.site.host, let pattern = FixedChoices.chatPathSites[hostSite.host],
           let names = ChatHost.pathSiteNames(fullPath, pattern: pattern, platform: hostSite.host) {
            site = Site(key: ([hostSite.host] + names.names).joined(separator: "/"), host: hostSite.host)
            path = names.rest
        }
        while path.hasSuffix("/") { path.removeLast() }
        if site.key == site.host, let suffix = FixedChoices.chatAMPPathSuffixes.first(where: path.hasSuffix) {
            path.removeLast(suffix.count)
            while path.hasSuffix("/") { path.removeLast() }
        }
        let ambiguous: ChatSiteOnlyReason? = path.hasPrefix("//") ? .ambiguousPath : nil

        let kept = FixedChoices.chatIdentityParameters.first { hostSite.host == $0.key || hostSite.host.hasSuffix("." + $0.key) }?.value ?? []
        let parameters = view.keyQuery.enumerated()
            .filter { kept.contains($0.element.name) }
            .sorted { ($0.element.name, $0.offset) < ($1.element.name, $1.offset) }
            .map { item in item.element.value.map { item.element.name + "=" + $0 } ?? item.element.name }
        return .address(ChatAddress(
            site: site, host: hostSite.host, path: path, parameters: parameters, route: view.keyRoute,
            siteOnly: unsafe ?? ambiguous
        ))
    }
}

/// Host rules: validation, the site boundary, same-site labels and path-based platforms.
enum ChatHost {
    enum Validated {
        case host(String)
        case refused(ChatNoThreadReason)
    }

    /// The host lowercased, in punycode, without a trailing dot, or why chat cannot use it.
    static func validate(_ url: URL) -> Validated {
        // `host(percentEncoded: false)` gives an internationalised host in punycode.
        guard let raw = url.host(percentEncoded: false), !raw.isEmpty, raw.utf8.count <= 254 else { return .refused(.invalidHost) }
        if raw.contains(":") { return .refused(.ipAddress) }
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard isValidHost(host) else { return .refused(.invalidHost) }
        if isIPv4(host) { return .refused(.ipAddress) }
        if FixedChoices.chatLocalHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return .refused(.localNetwork)
        }
        guard host.contains(".") else { return .refused(.singleLabel) }
        return .host(host)
    }

    /// The host's site and the host as keyed. The boundary comes first: a hosted platform's
    /// tenant (`alice.substack.com`) or the registrable domain, or the host itself when it is a
    /// public suffix. Only labels above that boundary can be same-site labels (`www.`, `m.`).
    static func site(of host: String, suffixes: PublicSuffixList) -> (site: ChatAddress.Site, host: String) {
        var siteHost: String
        var above: [Substring]
        if let platform = FixedChoices.chatSubdomainSites.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
            above = host == platform ? [] : host.dropLast(platform.count + 1).split(separator: ".")
            if let tenant = above.last, !(tenant == "www" && above.count == 1) {
                siteHost = tenant + "." + platform
                above.removeLast()
            } else {
                siteHost = platform
                above.removeAll()
            }
        } else {
            siteHost = suffixes.registrableDomain(of: host).map(String.init) ?? host
            above = host == siteHost ? [] : host.dropLast(siteHost.count + 1).split(separator: ".")
        }
        while let first = above.first, FixedChoices.chatSameSiteHostLabels.contains(String(first)) { above.removeFirst() }
        var keyed = (above.map(String.init) + [siteHost]).joined(separator: ".")
        if let alias = FixedChoices.chatHostAliases[keyed] {
            keyed = alias
            siteHost = alias
        }
        return (ChatAddress.Site(key: siteHost, host: siteHost), keyed)
    }

    /// A path-based platform's names from the start of a normalised path, lowercased, and the
    /// path after them; nil when the path does not start with safe names of the right shape.
    static func pathSiteNames(_ path: String, pattern: [String], platform: String) -> (names: [String], rest: String)? {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.first == "", segments.count > pattern.count else { return nil }
        var names: [String] = []
        for (segment, rule) in zip(segments.dropFirst(), pattern) {
            let name = segment.lowercased()
            guard (1...100).contains(name.utf8.count), name.utf8.allSatisfy(isSiteNameByte),
                  !SafetyView.isPrivateSegment(name), !SafetyView.isSearchSegment(name), !SafetyView.isOpaqueToken(name) else { return nil }
            switch rule {
            case "*": guard !name.hasPrefix("."), !name.hasPrefix("@") else { return nil }
            case "@*": guard name.hasPrefix("@"), name.count > 1 else { return nil }
            default: guard name == rule else { return nil }
            }
            names.append(name)
        }
        if let reserved = FixedChoices.chatPathSiteReserved[platform], reserved.contains(names[0]) { return nil }
        let rest = segments.dropFirst(pattern.count + 1)
        return (names, rest.isEmpty ? "" : "/" + rest.joined(separator: "/"))
    }

    /// A DNS name in ASCII: at most 253 bytes, labels of 1 to 63 letters, digits and hyphens.
    private static func isValidHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253 else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.utf8.allSatisfy { ASCII.isLetter($0) || ASCII.isDigit($0) || $0 == UInt8(ascii: "-") }
        }
    }

    /// An IPv4 address in any of the forms resolvers accept (`10.0.0.1`, `0x7f.1`): no top-level
    /// domain is numeric, so a numeric last label means an address.
    private static func isIPv4(_ host: String) -> Bool {
        guard let last = host.split(separator: ".").last else { return false }
        return last.utf8.allSatisfy(ASCII.isDigit) || (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit))
    }

    /// The contract's characters for a path-based site's names, lowercase.
    private static func isSiteNameByte(_ byte: UInt8) -> Bool {
        ASCII.isLower(byte) || ASCII.isDigit(byte) || "._~@-".utf8.contains(byte)
    }
}

/// Addresses that stand for another page: AMP cache copies and short links
/// (`FixedChoices.chatAMPCaches`, `FixedChoices.chatShortLinks`).
enum ChatRewrite {
    static func destination(of url: URL, host: String) -> URL? {
        let path = url.path(percentEncoded: true)
        if let template = FixedChoices.chatShortLinks[host] {
            let id = path.dropFirst()
            guard (1...64).contains(id.utf8.count),
                  id.utf8.allSatisfy({ ASCII.isLetter($0) || ASCII.isDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") })
            else { return nil }
            return URL(string: template + id)
        }
        let cache = FixedChoices.chatAMPCaches.first { key, _ in key.hasPrefix(".") ? host.hasSuffix(key) : host == key }
        guard let prefix = cache?.value, path.hasPrefix(prefix) else { return nil }
        let target = path.dropFirst(prefix.count)
        let rest = (url.query(percentEncoded: true).map { "?" + $0 } ?? "") + (url.fragment(percentEncoded: true).map { "#" + $0 } ?? "")
        if target.hasPrefix("s/") { return URL(string: "https://" + target.dropFirst(2) + rest) }
        return URL(string: "http://" + target + rest)
    }
}

/// The address taken apart for the safety rules, separately from the page key: fully
/// percent-decoded (an escaped `/` is a separator here), matrix parameters split off each
/// segment, the hash route's path and query apart, and a fragment that holds parameters
/// (`#access_token=...`) read as parameters. Also the pieces the page key keeps from the query
/// and the route, normalised.
struct SafetyView {
    /// Every path segment, of the path and of the hash route, decoded, without its matrix parameters.
    private(set) var segments: [String] = []
    /// The address's own path, decoded, lowercased, for the share-link routes.
    private(set) var path = ""
    /// Every parameter: query, matrix, the route's query and a parameter fragment; decoded.
    private(set) var parameters: [(name: String, value: String)] = []
    /// The query as the page key reads it (each part normalised, not decoded).
    private(set) var keyQuery: [(name: String, value: String?)] = []
    /// The hash route's path as the page key keeps it, or nil.
    private(set) var keyRoute: String?

    init(_ url: URL) {
        addPath(url.path(percentEncoded: true))
        path = "/" + segments.joined(separator: "/").lowercased()
        let query = url.query(percentEncoded: true) ?? ""
        addParameters(query)
        keyQuery = query.split(separator: "&").map { item in
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = PercentEncoding.normalized(parts[0], literal: PercentEncoding.queryLiteral)
            return (name, parts.count > 1 ? PercentEncoding.normalized(parts[1], literal: PercentEncoding.queryLiteral) : nil)
        }
        guard let fragment = url.fragment(percentEncoded: true) else { return }
        if fragment.hasPrefix("/") || fragment.hasPrefix("!") {
            let body = fragment.hasPrefix("!") ? fragment.dropFirst() : fragment[...]
            let parts = body.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            addPath(String(parts[0]))
            if parts.count > 1 { addParameters(String(parts[1])) }
            // The route's query is state, never a page's identity: the key keeps its path only.
            var route = PercentEncoding.normalized(fragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0], literal: PercentEncoding.fragmentLiteral)
            while route.hasSuffix("/") { route.removeLast() }
            keyRoute = route == "" || route == "!" ? nil : route
        } else if fragment.contains("=") {
            addParameters(fragment)
        }
    }

    /// Why these pieces make the address site only; nil when none does. `host` is the address's
    /// own host, for the share-link routes.
    func siteOnlyReason(host: String) -> ChatSiteOnlyReason? {
        let route = FixedChoices.chatShareLinkRoutes.first { host == $0.key || host.hasSuffix("." + $0.key) }
        if let prefixes = route?.value, prefixes.contains(where: path.hasPrefix) { return .shareLink }
        if segments.contains(where: Self.isPrivateSegment) { return .privatePath }
        if segments.contains(where: Self.isSearchSegment)
            || parameters.contains(where: { FixedChoices.chatSearchParameters.contains(Self.compact($0.name)) }) {
            return .searchResults
        }
        if parameters.contains(where: { Self.isSecretParameterName($0.name) || (!Self.isTracking($0.name) && Self.isOpaqueToken($0.value)) }) {
            return .secretParameter
        }
        if segments.contains(where: Self.isOpaqueToken) { return .secretSegment }
        return nil
    }

    private mutating func addPath(_ encoded: String) {
        let decoded = (encoded.removingPercentEncoding ?? encoded).replacingOccurrences(of: "\\", with: "/")
        for segment in decoded.split(separator: "/") {
            let pieces = segment.split(separator: ";", omittingEmptySubsequences: false)
            segments.append(String(pieces[0]))
            for matrix in pieces.dropFirst() { addParameter(matrix) }
        }
    }

    private mutating func addParameters(_ encoded: String) {
        for item in encoded.split(whereSeparator: { $0 == "&" || $0 == ";" }) {
            let decoded = item.contains("+") ? item.replacingOccurrences(of: "+", with: " ") : String(item)
            addParameter(Substring(decoded.contains("%") ? decoded.removingPercentEncoding ?? decoded : decoded))
        }
    }

    private mutating func addParameter(_ item: Substring) {
        let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        parameters.append((String(parts[0]), parts.count > 1 ? String(parts[1]) : ""))
    }

    // MARK: Rules

    /// A private page's segment: a private name as a whole (also written as one word, `signIn`),
    /// or a short route with a private word in it (`reset-password`, `account-settings`).
    static func isPrivateSegment(_ segment: String) -> Bool {
        let stem = dropExtension(segment)
        if FixedChoices.chatPrivatePathSegments.contains(compact(stem)) { return true }
        let words = words(of: stem)
        return words.count <= FixedChoices.chatShortRouteWords && words.contains(where: FixedChoices.chatPrivatePathWords.contains)
    }

    /// A results page's segment: `search`, `results`, or a short route with one of them in it.
    static func isSearchSegment(_ segment: String) -> Bool {
        let stem = dropExtension(segment)
        if FixedChoices.chatSearchPathSegments.contains(compact(stem)) { return true }
        let words = words(of: stem)
        return words.count <= FixedChoices.chatShortRouteWords && words.contains(where: FixedChoices.chatSearchPathSegments.contains)
    }

    /// A parameter name that names a secret: as a whole without separators (`accesstoken`,
    /// `APIKey`), by one of its words (`X-Amz-Signature`, `sessionid` as `session` + `id`), or
    /// by its ending (`csrftoken`).
    static func isSecretParameterName(_ name: String) -> Bool {
        let whole = compact(name)
        let secrets = FixedChoices.chatSecretParameterWords
        if secrets.contains(whole) || FixedChoices.chatSecretParameterEndings.contains(where: whole.hasSuffix) { return true }
        return words(of: name).contains { word in
            secrets.contains(word) || (word.hasSuffix("id") && secrets.contains(String(word.dropLast(2))))
        }
    }

    /// A campaign or ad-click parameter (`FixedChoices.chatTrackingParameters`, `utm_*`).
    static func isTracking(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.hasPrefix("utm_") || FixedChoices.chatTrackingParameters.contains(lowered)
    }

    /// An opaque token: a UUID, or at least `chatSecretTokenLength` characters (after a file
    /// extension) made only of a token's characters, that does not read as a slug.
    static func isOpaqueToken(_ text: String) -> Bool {
        // A handle's `@` (`@a3f9...`) does not make a token any less one.
        let text = text.hasPrefix("@") ? String(text.dropFirst()) : text
        if isUUID(text) { return true }
        let stem = dropExtension(text)
        guard stem.utf8.count >= FixedChoices.chatSecretTokenLength,
              stem.utf8.allSatisfy({ ASCII.isLetter($0) || ASCII.isDigit($0) || "-_.~+=/".utf8.contains($0) }) else { return false }
        return !readsAsSlug(stem)
    }

    /// Words, short numbers and short parts joined by separators, optionally ending in one short
    /// id after two words or more (`how-to-bake-bread-in-2026`, `IMG_20261129_123456`,
    /// `my-post-title-3f9a8b7c6d5e`). One unbroken run as long as a token is never a slug.
    static func readsAsSlug(_ text: String) -> Bool {
        let parts = text.split(whereSeparator: { "-_.~+=/".contains($0) })
        guard parts.count > 1 || parts.first.map({ $0.allSatisfy(\.isASCIIDigit) && $0.count <= FixedChoices.chatSlugNumberMaxDigits }) == true
        else { return false }
        var words = 0
        var mixedShorts = 0
        for (index, part) in parts.enumerated() {
            if isOrdinaryWord(part) {
                words += 1
            } else if part.allSatisfy(\.isASCIIDigit), part.count <= FixedChoices.chatSlugNumberMaxDigits {
                continue
            } else if part.count <= 4, part.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit }) {
                mixedShorts += 1
                if mixedShorts > 1 { return false }
            } else if index == parts.count - 1, words >= 2, part.count <= FixedChoices.chatSlugTrailingIDLength,
                      part.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit }) {
                continue
            } else {
                return false
            }
        }
        return words > 0 || parts.count == 1
    }

    /// A word as people write it: letters, all lowercase, capitalised, or a short acronym;
    /// shorter than a token; once four letters or longer, with enough vowels and no long run of
    /// consonants (`FixedChoices.chatWordMinVowelShare`, `chatWordMaxConsonantRun`).
    static func isOrdinaryWord(_ part: Substring) -> Bool {
        guard !part.isEmpty, part.count < FixedChoices.chatSecretTokenLength, part.allSatisfy(\.isASCIILetter) else { return false }
        let rest = part.dropFirst()
        let isAcronym = part.count <= 5 && part.allSatisfy(\.isUppercase)
        guard isAcronym || rest.allSatisfy(\.isLowercase) else { return false }
        if isAcronym || part.count < 4 { return true }
        var run = 0
        var vowels = 0
        for character in part.lowercased() {
            if "aeiouy".contains(character) {
                vowels += 1
                run = 0
            } else {
                run += 1
                if run > FixedChoices.chatWordMaxConsonantRun { return false }
            }
        }
        return Double(vowels) / Double(part.count) >= FixedChoices.chatWordMinVowelShare
    }

    /// Lowercased, letters and digits only: `access_token` and `AccessToken` both `accesstoken`.
    static func compact(_ text: String) -> String {
        let bytes = text.utf8.compactMap { byte -> UInt8? in
            ASCII.isDigit(byte) || ASCII.isLower(byte) ? byte : ASCII.isLetter(byte) ? byte + 32 : nil
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Words of a name, lowercased, split at anything but letters and digits and at case changes,
    /// acronyms kept whole: `APIKey` is `api`, `key`; `signIn` is `sign`, `in`; `X-Amz-Signature`
    /// is `x`, `amz`, `signature`.
    static func words(of text: String) -> [String] {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return asciiWords(of: Array(text.utf8)) }
        var words: [String] = []
        var word: [Character] = []
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                if !word.isEmpty { words.append(String(word).lowercased()) }
                word = []
                continue
            }
            if let previous = word.last, character.isUppercase {
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && next?.isLowercase == true) {
                    words.append(String(word).lowercased())
                    word = []
                }
            }
            word.append(character)
        }
        if !word.isEmpty { words.append(String(word).lowercased()) }
        return words
    }

    /// `words(of:)` over ASCII bytes, the common case, without building characters.
    private static func asciiWords(of bytes: [UInt8]) -> [String] {
        var words: [String] = []
        var start = 0
        func isUpper(_ byte: UInt8) -> Bool { ASCII.isLetter(byte) && !ASCII.isLower(byte) }
        func close(_ end: Int) {
            if end > start { words.append(String(decoding: bytes[start..<end].map { isUpper($0) ? $0 + 32 : $0 }, as: UTF8.self)) }
        }
        for index in bytes.indices {
            let byte = bytes[index]
            guard ASCII.isLetter(byte) || ASCII.isDigit(byte) else {
                close(index)
                start = index + 1
                continue
            }
            guard index > start, isUpper(byte) else { continue }
            let previous = bytes[index - 1]
            let next = index + 1 < bytes.count ? bytes[index + 1] : nil
            if ASCII.isLower(previous) || ASCII.isDigit(previous) || (isUpper(previous) && next.map(ASCII.isLower) == true) {
                close(index)
                start = index
            }
        }
        close(bytes.count)
        return words
    }

    /// The text without a short file extension (`.php`, `.html`, `.jpg`).
    static func dropExtension(_ text: String) -> String {
        guard let dot = text.lastIndex(of: "."), dot != text.startIndex else { return text }
        let ext = text[text.index(after: dot)...]
        guard (1...5).contains(ext.count), ext.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit }), ext.contains(where: \.isASCIILetter)
        else { return text }
        return String(text[..<dot])
    }

    private static func isUUID(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        return groups.map(\.count) == [8, 4, 4, 4, 12] && groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }
}

/// Byte classes in ASCII.
enum ASCII {
    static func isLower(_ byte: UInt8) -> Bool { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) }
    static func isLetter(_ byte: UInt8) -> Bool { isLower(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) }
    static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
}

extension Character {
    fileprivate var isASCIILetter: Bool { isASCII && isLetter }
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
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
            // ASCII is already in NFC; only text with other characters needs the (slower) mapping.
            let text = pending.allSatisfy({ $0 < 0x80 }) ? pending
                : String(validating: pending, as: UTF8.self).map { Array($0.precomposedStringWithCanonicalMapping.utf8) }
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
