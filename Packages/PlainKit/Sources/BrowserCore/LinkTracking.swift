import Foundation

/// Removes link tracking parameters (docs/decisions.md, "Link tracking parameters"; the lists are
/// `FixedChoices.linkClickIdentifiers` and its neighbours). Pure, so it tests without a web view.
///
/// Only the query's tracked names go: every other parameter keeps its place, its value and its
/// exact encoding, and the fragment stays. An address that changes nothing comes back as it was.
public enum LinkTracking {
    public enum Use: Sendable {
        /// A load Plain starts itself (a link from another app, a pasted or typed address): click
        /// identifiers only. Campaign tags stay, since sites read them for their own counts.
        case navigation
        /// A link the person copies or shares: click identifiers, campaign tags and share ids.
        case sharing
    }

    /// `url` without its tracking parameters for `use`; `url` itself when it has none, is not a
    /// web address, or would not be a valid address without them.
    public static func cleaned(_ url: URL, for use: Use) -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.percentEncodedQuery, !query.isEmpty
        else { return url }
        let host = Self.site(of: components.host)
        let items = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = items.filter { !isTracked(name(of: $0), host: host, use: use) }
        guard kept.count < items.count else { return url }
        components.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return components.url ?? url
    }

    /// Whether `url` carries any parameter `cleaned` would remove.
    public static func isTracked(_ url: URL, for use: Use) -> Bool {
        cleaned(url, for: use) != url
    }

    /// A parameter's name, decoded and in lower case (`utm_Source` and `utm%5Fsource` are one).
    static func name(of item: Substring) -> String {
        let raw = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let plus = raw.replacingOccurrences(of: "+", with: " ")
        return (plus.removingPercentEncoding ?? plus).lowercased()
    }

    static func isTracked(_ name: String, host: String?, use: Use) -> Bool {
        guard !name.isEmpty else { return false }
        if FixedChoices.linkClickIdentifiers.contains(name) { return true }
        guard use == .sharing else { return false }
        if FixedChoices.linkCampaignParameters.contains(name) { return true }
        if FixedChoices.linkCampaignPrefixes.contains(where: { name.hasPrefix($0) && name.count > $0.count }) { return true }
        guard let host else { return false }
        return FixedChoices.linkShareIdentifiers.contains { site, names in
            (host == site || host.hasSuffix("." + site)) && names.contains(name)
        }
    }

    /// The host in lower case without a leading `www.` or `m.`.
    static func site(of host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        for prefix in ["www.", "m."] where host.hasPrefix(prefix) {
            host.removeFirst(prefix.count)
        }
        return host
    }
}
