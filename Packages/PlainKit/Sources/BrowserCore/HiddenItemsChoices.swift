import Foundation

/// The items hidden on each site with Hide Distracting Items (docs/decisions.md, "Hide
/// Distracting Items"): per site (a host without `www.`, as every per-site choice), the CSS
/// selectors of what the user tapped away, in the order they hid them. Every page's start script
/// carries these, so they stay small: `FixedChoices.hiddenItemsPerSite` per site,
/// `FixedChoices.hiddenItemSelectorLimit` characters per selector, and
/// `FixedChoices.hiddenItemsTotalLimit` bytes in all, the site changed longest ago forgotten first.
public struct HiddenItemsChoices: Sendable, Equatable {
    /// The mark that also lifts a scroll lock the hidden item held (an overlay hidden while the
    /// page had stopped scrolling under it). Stored with the selectors; not a selector.
    public static let unlockScroll = "@unlock-scroll"

    /// Each site's selectors.
    public private(set) var sites: [String: [String]]
    /// The sites in the order their lists last changed, oldest first (which one goes past the cap).
    public private(set) var order: [String]

    public init(sites: [String: [String]] = [:], order: [String] = []) {
        self.sites = [:]
        self.order = []
        // Oldest first: the order given, then any site it left out.
        let known = order.filter { sites[$0] != nil }
        for site in known + sites.keys.filter({ !known.contains($0) }).sorted() {
            set(sites[site] ?? [], forSite: site)
        }
    }

    /// How many items `site` has hidden (the scroll mark is not an item).
    public func count(for site: String) -> Int {
        sites[site]?.filter { $0 != Self.unlockScroll }.count ?? 0
    }

    /// Replaces `site`'s list (empty forgets the site), within the caps.
    public mutating func set(_ selectors: [String], forSite site: String) {
        var kept: [String] = []
        for selector in selectors {
            let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= FixedChoices.hiddenItemSelectorLimit, !kept.contains(trimmed) else { continue }
            kept.append(trimmed)
        }
        // Past the per-site cap the oldest items go; the scroll mark stays while any item does.
        let marks = kept.filter { $0 == Self.unlockScroll }
        var items = kept.filter { $0 != Self.unlockScroll }
        if items.count > FixedChoices.hiddenItemsPerSite { items.removeFirst(items.count - FixedChoices.hiddenItemsPerSite) }
        order.removeAll { $0 == site }
        guard !items.isEmpty else {
            sites[site] = nil
            return
        }
        sites[site] = items + marks
        order.append(site)
        // Past the total cap the site changed longest ago goes (never the one just changed).
        while bytes > FixedChoices.hiddenItemsTotalLimit, order.count > 1 {
            sites[order.removeFirst()] = nil
        }
    }

    /// The stored size the page scripts carry: sites and selectors, in UTF-8.
    public var bytes: Int {
        sites.reduce(0) { sum, entry in sum + entry.key.utf8.count + entry.value.reduce(0) { $0 + $1.utf8.count + 3 } }
    }
}
