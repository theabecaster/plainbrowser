import CryptoKit
import Foundation

// Site chat's keys and eligibility (docs/research/site-chat.md, section 6), built to the wire
// contract's "Keys" (docs/research/site-chat-api.md). Pure rules: the shell passes the page's
// final URL and what it knows about the page; nothing here reads a web view or the network.
//
// The rules are a filter for the obvious, not permission to publish. Permission is the user's:
// before a page thread starts, the sheet shows the exact address that becomes public. A secret
// made of ordinary words (`/doc/correct-horse-battery-staple`), or shorter than
// `FixedChoices.chatSecretTokenLength`, passes them; that is the accepted risk. The site key is
// different: it is sent as soon as chat opens, before any confirmation, so anything that could
// make it private (an unlisted suffix, a tunnel or preview host, a token for a tenant) means no
// chat at all.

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
    /// No rule of the Public Suffix List names the host's suffix (`payroll.corp`): a private
    /// DNS zone, not a public site.
    case unlistedSuffix
    /// A tunnel to someone's machine, or a generated workspace or preview host
    /// (`FixedChoices.chatTunnelHostSuffixes`, `chatPreviewTenantMarkers`).
    case tunnelHost
    /// The label that would name the site reads as a token (`a3f9c0e1b2d4f6a8.github.io`).
    case opaqueSite
}

/// Why a page gets the site's thread but none of its own.
public enum ChatSiteOnlyReason: Sendable, Equatable {
    /// The site's front page: its thread is the site's.
    case siteHome
    /// A document, file or meeting share link (`FixedChoices.chatShareLinkRoutes`), or a share,
    /// invitation or download route (`FixedChoices.chatShareFirstSegments`).
    case shareLink
    /// Signing in, an account, mail, a cart, payment, admin or a personal list (`FixedChoices.chatPrivateFirstSegments`).
    case privatePath
    /// Search results.
    case searchResults
    /// A query, matrix or hash-route parameter whose name or value carries a secret.
    case secretParameter
    /// A path segment that reads as an opaque token: a private share link.
    case secretSegment
    /// A label of the host above the site reads as a token (`a3f9c0e1b2d4f6a8.example.com`).
    case opaqueHost
    /// A script page (`viewtopic.php`) with parameters beyond its identity ones: which of them
    /// name the page cannot be told.
    case unclearIdentity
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

/// A page's thread keys, as the server knows them, with their hashes made once, off the main
/// thread, when the keys were.
public struct ChatKeys: Sendable, Equatable {
    /// The site key: the registrable domain or a hosted tenant (`nytimes.com`, `alice.github.io`,
    /// `alice.substack.com`). Never a path.
    public let site: String
    /// The page key (`/2026/11/29/story`, `/watch?v=abc`, `//docs.example.com/intro`); nil when
    /// the page has no thread of its own, and then `eligibility` says why.
    public let pathKey: String?
    /// `.siteAndPage` with a page key, `.siteOnly` without.
    public let eligibility: ChatEligibility
    /// The site thread's hash (its page key is empty).
    public let siteHash: String
    /// The page thread's hash, looked up in the site answer's `pageHashes`.
    public let pageHash: String?

    init(site: String, pathKey: String?, eligibility: ChatEligibility) {
        self.site = site
        self.pathKey = pathKey
        self.eligibility = eligibility
        siteHash = ChatKey.urlHash(site: site, pathKey: "")
        pageHash = pathKey.map { ChatKey.urlHash(site: site, pathKey: $0) }
    }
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

    /// The page's keys and their hashes, or nil when it may have no thread. `canonical` is the
    /// page's `rel=canonical`; it names the page instead of the address only when it is on the
    /// same site, may have a page thread itself, and is not the front page for a deeper page,
    /// and only when the address itself may have a page thread. The first call builds the Public
    /// Suffix List (a few milliseconds); like every call it runs off the main thread.
    @concurrent
    public static func keys(for url: URL, canonical: URL? = nil, facts: ChatPageFacts = ChatPageFacts()) async -> ChatKeys? {
        if case .keys(let keys) = resolve(url, canonical: canonical, facts: facts) { return keys }
        return nil
    }

    /// The thread's hash: lowercase hex of SHA-256 over the UTF-8 of `site + "\n" + pathKey`.
    /// Internal: only keys this file made, so bounded and validated, are hashed (`ChatKeys` holds
    /// the results). A fixture that needs a hash takes it from `keys(for:)`.
    static func urlHash(site: String, pathKey: String) -> String {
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
        let site = address.site
        func siteOnly(_ reason: ChatSiteOnlyReason) -> Resolution { .keys(ChatKeys(site: site, pathKey: nil, eligibility: .siteOnly(reason))) }
        if address.siteOnly == .tooLong { return siteOnly(.tooLong) }
        if facts.hasPasswordField { return siteOnly(.passwordField) }
        if let reason = address.siteOnly { return siteOnly(reason) }

        var page = address
        if let canonical, case .address(let named) = ChatAddress.read(canonical, suffixes: suffixes), named.siteOnly == nil,
           named.site == address.site, !(named.isFrontOfHost && !address.isFrontOfHost) {
            page = named
        }
        let pathKey = page.pathKey
        if pathKey.isEmpty { return siteOnly(.siteHome) }
        if pathKey.utf8.count > FixedChoices.chatMaxPathKeyBytes { return siteOnly(.tooLong) }
        return .keys(ChatKeys(site: site, pathKey: pathKey, eligibility: .siteAndPage))
    }

    /// The facts that rule chat out, first match wins.
    private static func callerRefusal(_ facts: ChatPageFacts) -> ChatNoThreadReason? {
        if facts.isPrivate { return .privateTab }
        if facts.siteOptedOut { return .siteOptedOut }
        return nil
    }
}

/// A web address read the way chat keys it. The original address is checked first (length,
/// scheme, credentials, port, host, then every safety rule); an AMP cache copy, a short link or
/// another address of the same page is then rewritten and the destination checked the same way,
/// keeping the stricter answer.
struct ChatAddress: Sendable {
    /// The site key.
    let site: String
    /// Lowercase ASCII, no trailing dot, same-site labels above the site stripped, aliases applied.
    let host: String
    /// The path in one percent-encoding, trailing slashes dropped; "" for the front.
    let path: String
    /// The identity parameters kept, `name=value`, in name order.
    let parameters: [String]
    /// The hash route's path (`/inbox`, `!/post/1`) and its identity parameters; nil without one.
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
        let prefix = host == site ? "" : "//" + host
        var body = path
        if body.isEmpty, !parameters.isEmpty || route != nil { body = "/" }
        if !parameters.isEmpty { body += "?" + parameters.joined(separator: "&") }
        if let route { body += "#" + route }
        return prefix + body
    }

    /// The front page of its host: no path, identity parameters or route, whatever the host.
    var isFrontOfHost: Bool { path.isEmpty && parameters.isEmpty && route == nil }

    static func read(_ url: URL, suffixes: PublicSuffixList, rewriting: Bool = true) -> Read {
        // The length first, before Foundation takes the address apart.
        let text = url.absoluteString
        let overlong = text.utf8.count > FixedChoices.chatMaxAddressBytes
        if overlong, !ChatHost.hasShortAuthority(text) { return .refused(.invalidHost) }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .refused(.notWeb) }
        guard url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil else { return .refused(.credentials) }
        if let port = url.port, port != (scheme == "http" ? 80 : 443) { return .refused(.port) }
        let host: String
        switch ChatHost.validate(url) {
        case .refused(let reason): return .refused(reason)
        case .host(let valid): host = valid
        }
        let boundary: ChatHost.Boundary
        switch ChatHost.site(of: host, suffixes: suffixes) {
        case .refused(let reason): return .refused(reason)
        case .site(let found): boundary = found
        }

        // Past the cap nothing but the host is read: the site's thread.
        if overlong {
            return .address(ChatAddress(site: boundary.site, host: boundary.host, path: "", parameters: [], route: nil, siteOnly: .tooLong))
        }
        let view = SafetyView(url)
        var path = PercentEncoding.normalized(url.path(percentEncoded: true)[...], literal: PercentEncoding.pathLiteral)
        while path.hasSuffix("/") { path.removeLast() }
        let parameters = ChatParameters(host: boundary.host, path: path)
        let unsafe = view.siteOnlyReason(host: host, parameters: parameters) ?? (boundary.hasOpaqueLabel ? .opaqueHost : nil)

        if rewriting, let destination = ChatRewrite.destination(of: url, host: host, keyedHost: boundary.host) {
            switch read(destination, suffixes: suffixes, rewriting: false) {
            case .refused(let reason): return .refused(reason)
            case .address(let inner):
                return .address(ChatAddress(
                    site: inner.site, host: inner.host, path: inner.path, parameters: inner.parameters, route: inner.route,
                    siteOnly: unsafe ?? inner.siteOnly
                ))
            }
        }

        let ambiguous: ChatSiteOnlyReason? = path.hasPrefix("//") ? .ambiguousPath : nil
        let kept = parameters.identity(of: view.keyQuery)
        let unclear: ChatSiteOnlyReason? = view.isScriptPage && kept.hasOthers ? .unclearIdentity : nil
        let route = view.keyRoute.map { route in
            let routeKept = parameters.identity(of: view.keyRouteQuery).kept
            return routeKept.isEmpty ? route : route + "?" + routeKept.joined(separator: "&")
        }
        return .address(ChatAddress(
            site: boundary.site, host: boundary.host, path: path, parameters: kept.kept, route: route,
            siteOnly: unsafe ?? ambiguous ?? unclear
        ))
    }
}

/// Host rules: validation, the site boundary and same-site labels.
enum ChatHost {
    enum Validated {
        case host(String)
        case refused(ChatNoThreadReason)
    }

    /// Where the site is in a host.
    struct Boundary {
        /// The site key: the registrable domain or hosted tenant.
        let site: String
        /// The host as keyed: same-site labels above the site stripped, aliases applied.
        let host: String
        /// A label above the site reads as a token.
        let hasOpaqueLabel: Bool
    }

    enum Found {
        case site(Boundary)
        case refused(ChatNoThreadReason)
    }

    /// Whether the authority (after `//`, up to the path, query or fragment) is short enough to
    /// read cheaply; scans at most `FixedChoices.chatMaxAuthorityBytes` bytes past the scheme.
    static func hasShortAuthority(_ text: String) -> Bool {
        var utf8 = text.utf8[...]
        guard let colon = utf8.prefix(16).firstIndex(of: UInt8(ascii: ":")) else { return false }
        utf8 = utf8[utf8.index(after: colon)...]
        guard utf8.starts(with: "//".utf8) else { return false }
        utf8 = utf8.dropFirst(2)
        let window = utf8.prefix(FixedChoices.chatMaxAuthorityBytes + 1)
        return window.contains { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") }
            || window.count <= FixedChoices.chatMaxAuthorityBytes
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

    /// The site and the host as keyed. The boundary comes first: a hosted platform's tenant
    /// (`alice.substack.com`) or the registrable domain, or the host itself when it is a listed
    /// public suffix. Only labels above that boundary can be same-site labels (`www.`, `m.`).
    static func site(of host: String, suffixes: PublicSuffixList) -> Found {
        if FixedChoices.chatTunnelHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return .refused(.tunnelHost)
        }
        var siteHost: String
        var above: [Substring]
        var tenant: Substring?
        if let platform = FixedChoices.chatSubdomainSites.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
            above = host == platform ? [] : host.dropLast(platform.count + 1).split(separator: ".")
            if let label = above.last, !(above.count == 1 && FixedChoices.chatPlatformOwnLabels.contains(String(label))) {
                siteHost = label + "." + platform
                tenant = label
                above.removeLast()
            } else {
                siteHost = platform
                above.removeAll()
            }
        } else {
            guard let match = suffixes.match(host) else { return .refused(.invalidHost) }
            guard match.isListed else { return .refused(.unlistedSuffix) }
            // A wildcard rule's label (`a3f9….run.app` for `*.run.app`) is the host's own, not the
            // list's: a host that is only that is a generated name, and the label is checked too.
            if match.isWildcard, match.suffix.count == host.count { return .refused(.opaqueSite) }
            if match.isWildcard, let label = match.suffix.split(separator: ".").first, isOpaqueSiteLabel(label) {
                return .refused(.opaqueSite)
            }
            if let domain = suffixes.registrableDomain(of: host) {
                siteHost = String(domain)
                tenant = domain.split(separator: ".").first
            } else {
                // A listed suffix itself (`github.io`): the list names it, so it is public.
                siteHost = host
            }
            above = host == siteHost ? [] : host.dropLast(siteHost.count + 1).split(separator: ".")
        }
        if let tenant, isOpaqueSiteLabel(tenant) { return .refused(.opaqueSite) }
        if let tenant, let markers = FixedChoices.chatPreviewTenantMarkers.first(where: { siteHost.hasSuffix("." + $0.key) })?.value,
           markers.contains(where: tenant.contains) {
            return .refused(.tunnelHost)
        }
        while let first = above.first, FixedChoices.chatSameSiteHostLabels.contains(String(first)) { above.removeFirst() }
        let hasOpaqueLabel = above.contains { !isPunycode($0) && SafetyView.isOpaqueToken(String($0)) }
        var keyed = (above.map(String.init) + [siteHost]).joined(separator: ".")
        if let alias = FixedChoices.chatHostAliases[keyed] {
            keyed = alias
            siteHost = alias
        }
        guard isSiteKey(siteHost) else { return .refused(.invalidHost) }
        return .site(Boundary(site: siteHost, host: keyed, hasOpaqueLabel: hasOpaqueLabel))
    }

    /// A label that would name the site, judged more strictly than a path segment because it is
    /// sent before any confirmation: an opaque token, or from `chatHostLabelTokenLength` on, hex
    /// with a digit or a part mixing letters and digits that no word vouches for. An
    /// internationalised label (`xn--85x722f`) is a Unicode name in punycode, whose letters and
    /// digits are the encoding's, so it is not judged.
    static func isOpaqueSiteLabel(_ label: Substring) -> Bool {
        if isPunycode(label) { return false }
        let label = String(label)
        if SafetyView.isOpaqueToken(label) { return true }
        guard label.utf8.count >= FixedChoices.chatHostLabelTokenLength else { return false }
        let parts = label.split(separator: "-")
        if parts.contains(where: { $0.count >= FixedChoices.chatHostLabelTokenLength && $0.allSatisfy(\.isHexDigit)
            && $0.contains(where: \.isNumber) && $0.contains(where: \.isLetter) }) {
            return true
        }
        let mixed = parts.contains { $0.contains(where: \.isNumber) && $0.contains(where: \.isLetter) }
        return mixed && !SafetyView.readsAsSlug(label)
    }

    /// An internationalised label in its ASCII form (RFC 5890's `xn--` prefix).
    static func isPunycode(_ label: Substring) -> Bool { label.hasPrefix("xn--") }

    /// The contract's site check: 2 to 11 labels of 1 to 63 letters, digits and hyphens, at most
    /// 253 bytes.
    static func isSiteKey(_ site: String) -> Bool {
        let labels = site.split(separator: ".", omittingEmptySubsequences: false)
        return site.utf8.count <= 253 && (2...11).contains(labels.count) && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.utf8.allSatisfy { ASCII.isLower($0) || ASCII.isDigit($0) || $0 == UInt8(ascii: "-") }
        }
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
}

/// Which query parameters name a page on a host: identity ones are kept, tracking and the host's
/// ignored ones are dropped quietly, the rest are dropped and counted (`hasOthers`).
struct ChatParameters {
    let identity: Set<String>
    let ignored: Set<String>
    /// Identity parameters whose public ids skip the opaque-value check, with their prefixes.
    let publicIDs: [String: [String]]

    /// The rules for a host and its normalised path: a `host/path` entry for that exact route
    /// first, then the host's own entry, then the common ones.
    init(host: String, path: String) {
        func entry<Value>(_ table: [String: Value]) -> Value? {
            func matches(_ key: String) -> Bool { host == key || host.hasSuffix("." + key) }
            let route = table.first { key, _ in
                guard let slash = key.firstIndex(of: "/") else { return false }
                return matches(String(key[..<slash])) && key[slash...] == path
            }
            return route?.value ?? table.first { !$0.key.contains("/") && matches($0.key) }?.value
        }
        identity = entry(FixedChoices.chatSiteIdentityParameters) ?? FixedChoices.chatIdentityParameters
        ignored = entry(FixedChoices.chatIgnoredParameters) ?? []
        publicIDs = entry(FixedChoices.chatPublicIDParameters) ?? [:]
    }

    /// A value that is one of this route's public ids (`list=PL…` on YouTube's playlist page).
    func isPublicID(name: String, value: String) -> Bool {
        guard let prefixes = publicIDs[name.lowercased()], value.utf8.count <= FixedChoices.chatPublicIDMaxLength else { return false }
        return prefixes.contains(where: value.hasPrefix)
            && value.utf8.allSatisfy { ASCII.isLetter($0) || ASCII.isDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
    }

    /// A parameter that is neither identity nor something else that is known: tracking, or ignored here.
    func isQuiet(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return ignored.contains(lowered) || FixedChoices.chatTrackingParameters.contains(lowered)
            || FixedChoices.chatTrackingParameterPrefixes.contains(where: lowered.hasPrefix)
    }

    /// The identity parameters, `name=value`, sorted by name (then as written), and whether
    /// others were there.
    func identity(of query: [(name: String, value: String?)]) -> (kept: [String], hasOthers: Bool) {
        var hasOthers = false
        var kept: [(offset: Int, name: String, item: String)] = []
        for (offset, parameter) in query.enumerated() {
            let lowered = parameter.name.lowercased()
            if identity.contains(lowered), !ignored.contains(lowered) {
                kept.append((offset, parameter.name, parameter.value.map { parameter.name + "=" + $0 } ?? parameter.name))
            } else if !isQuiet(parameter.name) {
                hasOthers = true
            }
        }
        return (kept.sorted { ($0.name, $0.offset) < ($1.name, $1.offset) }.map(\.item), hasOthers)
    }
}

/// Addresses that stand for another page: AMP cache copies, short links and a site's other
/// addresses of one page (`FixedChoices.chatAMPCaches`, `chatShortLinks`, `chatPageAliases`).
enum ChatRewrite {
    static func destination(of url: URL, host: String, keyedHost: String) -> URL? {
        let path = url.path(percentEncoded: true)
        if let template = FixedChoices.chatShortLinks[host] {
            let id = path.dropFirst()
            guard (1...FixedChoices.chatShortLinkMaxIDLength).contains(id.utf8.count),
                  id.utf8.allSatisfy({ ASCII.isLetter($0) || ASCII.isDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") })
            else { return nil }
            return URL(string: template + id)
        }
        let cache = FixedChoices.chatAMPCaches.first { key, _ in key.hasPrefix(".") ? host.hasSuffix(key) : host == key }
        if let prefix = cache?.value, path.hasPrefix(prefix) {
            let target = path.dropFirst(prefix.count)
            let rest = (url.query(percentEncoded: true).map { "?" + $0 } ?? "") + (url.fragment(percentEncoded: true).map { "#" + $0 } ?? "")
            if target.hasPrefix("s/") { return URL(string: "https://" + target.dropFirst(2) + rest) }
            return URL(string: "http://" + target + rest)
        }
        if let aliases = FixedChoices.chatPageAliases.first(where: { keyedHost == $0.key || keyedHost.hasSuffix("." + $0.key) })?.value {
            var trimmed = path[...]
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
            let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            for alias in aliases {
                guard let page = Self.page(segments, pattern: alias.pattern, page: alias.page) else { continue }
                guard page != trimmed else { return nil }
                return URL(string: "https://" + keyedHost + page)
            }
        }
        return nil
    }

    /// `page` with the pattern's names filled in, when `segments` match the whole pattern.
    private static func page(_ segments: ArraySlice<Substring>, pattern: String, page: String) -> String? {
        let rules = pattern.split(separator: "/")
        guard rules.count == segments.count else { return nil }
        var page = page
        for (rule, segment) in zip(rules, segments) {
            if rule.hasPrefix("{") {
                guard !segment.isEmpty, !rule.hasSuffix("#}") || segment.allSatisfy(\.isASCIIDigit) else { return nil }
                page = page.replacingOccurrences(of: rule, with: segment)
            } else if rule != segment {
                return nil
            }
        }
        return page
    }
}

/// The address taken apart for the safety rules, separately from the page key: fully
/// percent-decoded (an escaped `/` is a separator here), matrix parameters split off each
/// segment, the hash route's path and query apart, and a fragment that holds parameters
/// (`#access_token=...`) read as parameters. Also the pieces the page key keeps from the query
/// and the route, normalised.
struct SafetyView {
    /// The path's segments, decoded, without their matrix parameters.
    private(set) var pathSegments: [String] = []
    /// The hash route's segments, the same way.
    private(set) var routeSegments: [String] = []
    /// Every parameter: query, matrix, the route's query and a parameter fragment; decoded.
    private(set) var parameters: [(name: String, value: String)] = []
    /// The query and the route's query as the page key reads them (each part normalised).
    private(set) var keyQuery: [(name: String, value: String?)] = []
    private(set) var keyRouteQuery: [(name: String, value: String?)] = []
    /// The hash route's path as the page key keeps it, or nil.
    private(set) var keyRoute: String?

    init(_ url: URL) {
        pathSegments = Self.segments(url.path(percentEncoded: true), parameters: &parameters)
        let query = url.query(percentEncoded: true) ?? ""
        addParameters(query)
        keyQuery = Self.keyItems(query[...])
        guard let fragment = url.fragment(percentEncoded: true) else { return }
        if fragment.hasPrefix("/") || fragment.hasPrefix("!") {
            let parts = fragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let routePath = parts[0].hasPrefix("!") ? parts[0].dropFirst() : parts[0]
            routeSegments = Self.segments(String(routePath), parameters: &parameters)
            if parts.count > 1 {
                addParameters(String(parts[1]))
                keyRouteQuery = Self.keyItems(parts[1])
            }
            var route = PercentEncoding.normalized(parts[0], literal: PercentEncoding.fragmentLiteral)
            while route.hasSuffix("/") { route.removeLast() }
            keyRoute = route == "" || route == "!" ? nil : route
        } else if fragment.contains("=") {
            addParameters(fragment)
        }
    }

    /// The path's last segment is a script (`viewtopic.php`) or an `index.*` page.
    var isScriptPage: Bool {
        guard let last = pathSegments.last?.lowercased(), let dot = last.lastIndex(of: ".") else { return false }
        return FixedChoices.chatScriptExtensions.contains(String(last[last.index(after: dot)...])) || last[..<dot] == "index"
    }

    /// Why these pieces make the address site only; nil when none does. `host` is the address's
    /// own host, for the share-link routes; `parameters` the host's parameter rules.
    func siteOnlyReason(host: String, parameters rules: ChatParameters) -> ChatSiteOnlyReason? {
        let path = "/" + pathSegments.joined(separator: "/").lowercased()
        let route = FixedChoices.chatShareLinkRoutes.first { host == $0.key || host.hasSuffix("." + $0.key) }
        if let prefixes = route?.value, prefixes.contains(where: path.hasPrefix) { return .shareLink }
        let firsts = Self.firstSegments(pathSegments) + Self.firstSegments(routeSegments)
        let checked = parameters.filter { !rules.isQuiet($0.name) }
        if firsts.contains(where: { Self.matches($0, FixedChoices.chatPrivateFirstSegments, words: FixedChoices.chatPrivateFirstSegmentWords) }) {
            return .privatePath
        }
        if (pathSegments + routeSegments).contains(where: { FixedChoices.chatSearchPathSegments.contains(Self.compact(Self.dropExtension($0))) })
            || checked.contains(where: { FixedChoices.chatSearchParameters.contains(Self.compact($0.name)) }) {
            return .searchResults
        }
        let exempt = FixedChoices.chatShareFirstSegmentExemptions.first { host == $0.key || host.hasSuffix("." + $0.key) }?.value ?? []
        let shares = FixedChoices.chatShareFirstSegments.subtracting(exempt)
        if firsts.contains(where: { Self.matches($0, shares, words: shares) }) { return .shareLink }
        if checked.contains(where: { Self.isSecretParameterName($0.name) || (Self.isOpaqueToken($0.value) && !rules.isPublicID(name: $0.name, value: $0.value)) }) {
            return .secretParameter
        }
        if (pathSegments + routeSegments).contains(where: Self.isOpaqueToken) { return .secretSegment }
        return nil
    }

    // MARK: Taking the address apart

    private static func segments(_ encoded: String, parameters: inout [(name: String, value: String)]) -> [String] {
        let decoded = (encoded.contains("%") ? encoded.removingPercentEncoding ?? encoded : encoded)
            .replacingOccurrences(of: "\\", with: "/")
        var segments: [String] = []
        for segment in decoded.split(separator: "/") {
            let pieces = segment.split(separator: ";", omittingEmptySubsequences: false)
            segments.append(String(pieces[0]))
            for matrix in pieces.dropFirst() { parameters.append(parameter(matrix)) }
        }
        return segments
    }

    private mutating func addParameters(_ encoded: String) {
        for item in encoded.split(whereSeparator: { $0 == "&" || $0 == ";" }) {
            let decoded = item.contains("+") ? item.replacingOccurrences(of: "+", with: " ") : String(item)
            parameters.append(Self.parameter(Substring(decoded.contains("%") ? decoded.removingPercentEncoding ?? decoded : decoded)))
        }
    }

    private static func parameter(_ item: Substring) -> (name: String, value: String) {
        let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
    }

    private static func keyItems(_ query: Substring) -> [(name: String, value: String?)] {
        query.split(separator: "&").map { item in
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = PercentEncoding.normalized(parts[0], literal: PercentEncoding.queryLiteral)
            return (name, parts.count > 1 ? PercentEncoding.normalized(parts[1], literal: PercentEncoding.queryLiteral) : nil)
        }
    }

    /// The segments that can name a route: the first, and the next one too when the first looks
    /// like a locale (`en`, `en-US`, `zh-Hans`, `es-419`). Both are checked, since a two-letter
    /// route (`dl`) looks like a locale as well.
    private static func firstSegments(_ segments: [String]) -> [String] {
        guard let first = segments.first else { return [] }
        return isLocale(first) && segments.count > 1 ? [first, segments[1]] : [first]
    }

    /// A language tag's shape as sites put it in paths: two letters, then an optional region or
    /// script.
    private static func isLocale(_ segment: String) -> Bool {
        let parts = segment.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "_" })
        guard (1...2).contains(parts.count), parts[0].count == 2, parts[0].allSatisfy(\.isASCIILetter) else { return false }
        return parts.count == 1 || ((2...4).contains(parts[1].count) && parts[1].allSatisfy { $0.isASCIILetter || $0.isASCIIDigit })
    }

    // MARK: Rules

    /// A segment named by `names` as a whole (letters and digits only, so `sign-in` is
    /// `signin`), or holding one of `words` as a word of `chatRouteWordMinLength` letters or more.
    static func matches(_ segment: String, _ names: Set<String>, words: Set<String>) -> Bool {
        let stem = dropExtension(segment)
        if names.contains(compact(stem)) { return true }
        return Self.words(of: stem).contains { $0.count >= FixedChoices.chatRouteWordMinLength && words.contains($0) }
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

    /// An opaque token: a UUID, or a run of a token's characters at least
    /// `chatSecretTokenLength` long (after a file extension) that does not read as a slug. Any
    /// other character splits runs instead of hiding them (`QmZpRtWxYbNcVjKhLfDsGaHu!`).
    static func isOpaqueToken(_ text: String) -> Bool {
        let runs = text.split { character in
            !(character.isASCIILetter || character.isASCIIDigit || "-_.~+=/".contains(character))
        }
        return runs.contains { run in
            let run = String(run)
            let stem = dropExtension(run)
            if isUUID(run) || isUUID(stem) || isHexToken(stem) { return true }
            return stem.utf8.count >= FixedChoices.chatSecretTokenLength && !readsAsSlug(stem)
        }
    }

    /// Hex at least `chatSecretHexLength` long with a letter in it, in one part or across the
    /// whole run once separators are dropped (`a3f9c0e1-b2d4f6a8`), whatever the word tests say.
    static func isHexToken(_ stem: String) -> Bool {
        func isHex(_ text: some StringProtocol) -> Bool {
            text.count >= FixedChoices.chatSecretHexLength && text.allSatisfy(\.isHexDigit) && text.contains(where: \.isLetter)
        }
        let parts = stem.split(whereSeparator: { "-_.~+=/".contains($0) })
        return parts.contains(where: isHex) || isHex(parts.joined())
    }

    /// Parts joined by separators that read as a title or a name: word-like letters (most of
    /// them), numbers, a few short mixed parts (`v2`, `128GB`) and one short trailing id after
    /// words (`my-post-title-3f9a8b7c6d5e`). Mixed parts need a real word (four letters or more)
    /// beside them; one- to three-letter chunks never vouch (`a3f9-bec-d2c8-efa`), and count
    /// toward the word share only with a vowel (`how-to-do-it`, not `Qm-Zp-Rt`). A long part
    /// mixing letters and digits never reads as a slug.
    static func readsAsSlug(_ text: String) -> Bool {
        let parts = text.split(whereSeparator: { "-_.~+=/".contains($0) })
        var letters = 0
        var wordLetters = 0
        var words = 0
        var mixedShorts = 0
        var needsWord = false
        for (index, part) in parts.enumerated() {
            if part.allSatisfy(\.isASCIIDigit) {
                guard part.count <= FixedChoices.chatSlugNumberMaxDigits else { return false }
            } else if part.allSatisfy(\.isASCIILetter) {
                letters += part.count
                if part.count < FixedChoices.chatSlugMinWordLength {
                    if part.utf8.contains(where: { FixedChoices.chatWordVowels.contains($0 | 0x20) }) { wordLetters += part.count }
                } else {
                    let wordLike = wordLikeLetters(part)
                    wordLetters += wordLike
                    if wordLike == part.count { words += 1 }
                }
            } else if part.count <= FixedChoices.chatSlugShortMixedLength {
                mixedShorts += 1
                needsWord = true
                guard mixedShorts <= FixedChoices.chatSlugMaxShortMixed else { return false }
            } else if !(index == parts.count - 1 && words >= FixedChoices.chatSlugTrailingIDMinWords
                        && part.count <= FixedChoices.chatSlugTrailingIDLength) {
                return false
            }
        }
        if needsWord, words == 0 { return false }
        guard letters > 0 else { return mixedShorts == 0 }
        return Double(wordLetters) / Double(letters) >= FixedChoices.chatSlugWordShare
    }

    /// How many of a letters-only part's letters sit in word-like humps. Humps are split at case
    /// changes with acronyms kept whole (`encode`, `URI`, `Component`); if they average fewer than
    /// `chatWordMinHumpLength` letters the part flips case like random text and none count.
    static func wordLikeLetters(_ part: Substring) -> Int {
        let humps = humps(of: Array(part.utf8))
        guard !humps.isEmpty else { return 0 }
        if humps.count > 1, Double(part.count) / Double(humps.count) < FixedChoices.chatWordMinHumpLength { return 0 }
        return humps.reduce(0) { total, hump in isWordLike(hump) ? total + hump.count : total }
    }

    /// One hump: an acronym, a short word, or letters with the vowels and consonant pattern of a word.
    private static func isWordLike(_ hump: [UInt8]) -> Bool {
        if hump.count <= FixedChoices.chatAcronymMaxLength, hump.allSatisfy({ !ASCII.isLower($0) }) { return true }
        if hump.count < FixedChoices.chatWordMinCheckedLength { return true }
        let lowered = hump.map { ASCII.isLower($0) ? $0 : $0 + 32 }
        let isVowel = lowered.map { FixedChoices.chatWordVowels.contains($0) }
        let vowels = isVowel.filter { $0 }.count
        var run = 0
        for vowel in isVowel {
            run = vowel ? 0 : run + 1
            if run > FixedChoices.chatWordMaxConsonantRun { return false }
        }
        let share = Double(vowels) / Double(hump.count)
        guard hump.count >= FixedChoices.chatWordLongLength else { return share >= FixedChoices.chatWordMinVowelShare }
        let consonantPairs = zip(isVowel, isVowel.dropFirst()).filter { !$0 && !$1 }.count
        return share >= FixedChoices.chatWordLongMinVowelShare
            && Double(consonantPairs) / Double(hump.count - 1) <= FixedChoices.chatWordLongMaxConsonantPairs
    }

    /// Letters split at case changes, acronyms kept whole: `encodeURIComponent` is `encode`,
    /// `URI`, `Component`; `QmZp` is `Qm`, `Zp`.
    private static func humps(of bytes: [UInt8]) -> [[UInt8]] {
        var humps: [[UInt8]] = []
        var start = 0
        for index in bytes.indices where index > start {
            let byte = bytes[index]
            guard !ASCII.isLower(byte) else { continue }
            let previous = bytes[index - 1]
            let nextIsLower = index + 1 < bytes.count && ASCII.isLower(bytes[index + 1])
            if ASCII.isLower(previous) || (!ASCII.isLower(previous) && nextIsLower) {
                humps.append(Array(bytes[start..<index]))
                start = index
            }
        }
        if start < bytes.count { humps.append(Array(bytes[start...])) }
        return humps
    }

    /// Lowercased, letters and digits only: `access_token` and `AccessToken` both `accesstoken`.
    static func compact(_ text: String) -> String {
        let bytes = text.utf8.compactMap { byte -> UInt8? in
            ASCII.isDigit(byte) || ASCII.isLower(byte) ? byte : ASCII.isLetter(byte) ? byte + 32 : nil
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Words of a name, lowercased, split at anything but letters and digits and at case changes,
    /// acronyms kept whole: `APIKey` is `api`, `key`; `signIn` is `sign`, `in`.
    static func words(of text: String) -> [String] {
        var words: [String] = []
        for piece in text.split(whereSeparator: { !($0.isASCIILetter || $0.isASCIIDigit) }) {
            let bytes = Array(piece.utf8)
            var start = 0
            for index in bytes.indices where index > start {
                let byte = bytes[index]
                guard ASCII.isLetter(byte), !ASCII.isLower(byte) else { continue }
                let previous = bytes[index - 1]
                let nextIsLower = index + 1 < bytes.count && ASCII.isLower(bytes[index + 1])
                if ASCII.isLower(previous) || ASCII.isDigit(previous) || (ASCII.isLetter(previous) && nextIsLower) {
                    words.append(compact(String(decoding: bytes[start..<index], as: UTF8.self)))
                    start = index
                }
            }
            words.append(compact(String(decoding: bytes[start...], as: UTF8.self)))
        }
        return words
    }

    /// The text without a short file extension (`.php`, `.html`, `.jpg`).
    static func dropExtension(_ text: String) -> String {
        guard let dot = text.lastIndex(of: "."), dot != text.startIndex else { return text }
        let ext = text[text.index(after: dot)...]
        guard (1...FixedChoices.chatFileExtensionMaxLength).contains(ext.count),
              ext.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit }), ext.contains(where: \.isASCIILetter)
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
