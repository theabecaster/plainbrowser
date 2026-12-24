import Foundation

/// Persists the sites where the user turned blocking off ("Turn off on this site" in the page
/// menu). Blocking is always on everywhere else; there is no global switch (docs/plan.md, 4b).
///
/// The store owns persistence only. `ContentBlocker` keeps the set in memory and calls `save`
/// after every change, one save at a time, in order.
public protocol SiteAllowListStore: Sendable {
    func loadAllowedSites() async throws -> Set<String>
    func saveAllowedSites(_ sites: Set<String>) async throws
    /// The sites where the user chose Open Anyway on a page the pages list blocked
    /// (`ContentBlocker.openPageAnyway`): there that list stays off, the others stay on.
    func loadOpenedPages() async throws -> Set<String>
    func saveOpenedPages(_ sites: Set<String>) async throws
}

extension SiteAllowListStore {
    /// A store that keeps no pages opened anyway (tests, previews).
    public func loadOpenedPages() async throws -> Set<String> { [] }
    public func saveOpenedPages(_ sites: Set<String>) async throws {}
}

/// How a page's host maps to an allow-list entry.
///
/// A site is a host without a leading `www.`. An entry covers that host and its subdomains, so
/// turning blocking off on `www.example.com` also covers `example.com` and `m.example.com`, but
/// turning it off on `m.example.com` does not cover `example.com`.
public enum SiteKey {
    /// The allow-list key for `host`, or nil when there is no host (for example `about:blank`).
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
    /// Calls `body` with each entry that covers `site` (`host(_:isIn:)`): `site` itself, then
    /// each parent domain (`m.example.com`, `example.com`, `com`). One call per label.
    static func forEachEntry(covering site: String, _ body: (String) -> Void) {
        var candidate = Substring(site)
        while true {
            body(String(candidate))
            guard let dot = candidate.firstIndex(of: ".") else { return }
            candidate = candidate[candidate.index(after: dot)...]
        }
    }

    /// Takes `site` and every entry that covers it out of `sites`: one lookup per label, whatever
    /// the set's size.
    static func removeEntries(covering site: String, from sites: inout Set<String>) {
        forEachEntry(covering: site) { sites.remove($0) }
    }
}

/// A private session's site choices layered over a regular set of `SiteKey` entries: the
/// session's latest choice decides each entry it touched, the regular set decides the rest. The
/// result is kept, so a check reads it like the regular set; it is rebuilt only when the regular
/// set changes (`rebase`). Memory only, as the private session is.
///
/// Same result as replaying every choice in order over the regular set: a choice touches only its
/// own entries (an insert its site, a removal the site and the entries covering it), so each
/// entry ends as its last choice left it.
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

    /// Takes `site` and the entries covering it out of the set. `base` is the regular set now.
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
