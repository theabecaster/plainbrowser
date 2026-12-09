import Foundation

/// Removes link tracking parameters (docs/decisions.md, "Link tracking parameters"; the lists are
/// `FixedChoices.linkAdClickIdentifiers` and its neighbours). Pure, so it tests without a web view.
///
/// Only the query's tracked names go: every other parameter keeps its place, its value and its
/// exact encoding, and the fragment stays. An address that changes nothing comes back as it was.
public enum LinkTracking {
    public enum Use: Sendable {
        /// A load Plain starts itself (a link from another app, a pasted or typed address): ad
        /// click identifiers only. Everything else loads as written.
        case navigation
        /// A link the person copies or shares: click, email and affiliate identifiers, campaign
        /// tags and share ids.
        case sharing
    }

    /// `url` without its tracking parameters for `use`; `url` itself when it has none, is not an
    /// absolute web address, is signed (`FixedChoices.linkSignatureParameters`), or would not be a
    /// valid address without them.
    public static func cleaned(_ url: URL, for use: Use) -> URL {
        // A relative address (one with a base) is left whole: its parts can't be rebuilt alone.
        guard url.baseURL == nil, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.isEmpty == false,
              let query = components.percentEncodedQuery, !query.isEmpty
        else { return url }
        let items = query.split(separator: "&", omittingEmptySubsequences: false)
        let names = items.map(name(of:))
        // A signed address: any change breaks its signature.
        if names.contains(where: { FixedChoices.linkSignatureParameters.contains($0.lowercased()) }) { return url }
        let host = Self.site(of: components.host)
        let kept = zip(items, names).filter { !isTracked($0.1, host: host, use: use) }.map(\.0)
        guard kept.count < items.count else { return url }
        // Nothing but empty pieces left (`?&fbclid=1`): no query, not a bare `?`.
        components.percentEncodedQuery = kept.allSatisfy(\.isEmpty) ? nil : kept.joined(separator: "&")
        return components.url ?? url
    }

    /// Whether `url` carries any parameter `cleaned` would remove.
    public static func isTracked(_ url: URL, for use: Use) -> Bool {
        cleaned(url, for: use) != url
    }

    /// A parameter's name, decoded (`utm%5Fsource` is `utm_source`); its case is kept: names
    /// match exactly as the lists write them, so a site's own `GCLID` or `UTM_Source` stays.
    static func name(of item: Substring) -> String {
        let raw = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let plus = raw.replacingOccurrences(of: "+", with: " ")
        return plus.removingPercentEncoding ?? plus
    }

    static func isTracked(_ name: String, host: String?, use: Use) -> Bool {
        guard !name.isEmpty else { return false }
        if FixedChoices.linkAdClickIdentifiers.contains(name) { return true }
        guard use == .sharing else { return false }
        if FixedChoices.linkMessageIdentifiers.contains(name) || FixedChoices.linkCampaignParameters.contains(name) { return true }
        guard let host else { return false }
        return FixedChoices.linkShareIdentifiers.contains { site, names in
            (host == site || host.hasSuffix("." + site)) && names.contains(name)
        }
    }

    /// The host in lower case without a leading `www.` or `m.`, or a trailing dot.
    static func site(of host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        for prefix in ["www.", "m."] where host.hasPrefix(prefix) {
            host.removeFirst(prefix.count)
        }
        return host
    }
}
