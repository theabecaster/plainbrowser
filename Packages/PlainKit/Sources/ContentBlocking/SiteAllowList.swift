import Foundation

/// Persistence only: `ContentBlocker` keeps the set in memory and calls `save` after every change,
/// one save at a time, in order.
public protocol SiteAllowListStore: Sendable {
    func loadAllowedSites() async throws -> Set<String>
    func saveAllowedSites(_ sites: Set<String>) async throws
    /// Where the user chose Open Anyway (`ContentBlocker.openPageAnyway`): there the pages list
    /// stays off, the others stay on.
    func loadOpenedPages() async throws -> Set<String>
    func saveOpenedPages(_ sites: Set<String>) async throws
}

extension SiteAllowListStore {
    /// For stores that keep none (tests, previews).
    public func loadOpenedPages() async throws -> Set<String> { [] }
    public func saveOpenedPages(_ sites: Set<String>) async throws {}
}

/// A site is a host without a leading `www.`. An entry covers that host and its subdomains: turning
/// blocking off on `www.example.com` also covers `m.example.com`, but not the other way round.
public enum SiteKey {
    /// Nil when there is no host (for example `about:blank`).
    public static func site(forHost host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    /// Whether `host` belongs to one of `sites`: equal to an entry or a subdomain of one.
    public static func host(_ host: String?, isIn sites: Set<String>) -> Bool {
        guard !sites.isEmpty, var candidate = site(forHost: host) else { return false }
        while true {
            if sites.contains(candidate) { return true }
            guard let dot = candidate.firstIndex(of: ".") else { return false }
            candidate = String(candidate[candidate.index(after: dot)...])
        }
    }
}

extension SiteKey {
    /// `site` itself, then each parent domain (`m.example.com`, `example.com`, `com`).
    static func forEachEntry(covering site: String, _ body: (String) -> Void) {
        var candidate = Substring(site)
        while true {
            body(String(candidate))
            guard let dot = candidate.firstIndex(of: ".") else { return }
            candidate = candidate[candidate.index(after: dot)...]
        }
    }

    /// One lookup per label, whatever the set's size.
    static func removeEntries(covering site: String, from sites: inout Set<String>) {
        forEachEntry(covering: site) { sites.remove($0) }
    }
}

/// A private session's choices layered over the regular set of `SiteKey` entries: its latest choice
/// decides each entry it touched, the regular set decides the rest. Rebuilt only when the regular
/// set changes (`rebase`). Memory only.
struct SiteOverlay {
    /// The entries the session decided: true in the set, false out of it.
    private var choices: [String: Bool] = [:]
    /// The regular set with `choices` over it. Meaningful only while `isActive`.
    private(set) var sites: Set<String> = []

    /// True once the session made a choice.
    var isActive: Bool { !choices.isEmpty }

    /// Puts `site` in the set. `base` is the regular set now.
    mutating func insert(_ site: String, over base: Set<String>) {
        if choices.isEmpty { sites = base }
        choices[site] = true
        sites.insert(site)
    }

    /// `base` is the regular set now.
    mutating func removeEntries(covering site: String, over base: Set<String>) {
        if choices.isEmpty { sites = base }
        SiteKey.forEachEntry(covering: site) { entry in
            choices[entry] = false
            sites.remove(entry)
        }
    }

    /// The regular set changed: the session's choices go over the new one.
    mutating func rebase(_ base: Set<String>) {
        guard !choices.isEmpty else { return }
        var sites = base
        for (entry, included) in choices {
            if included { sites.insert(entry) } else { sites.remove(entry) }
        }
        self.sites = sites
    }

    /// The private session ended.
    mutating func removeAll() {
        choices = [:]
        sites = []
    }
}
