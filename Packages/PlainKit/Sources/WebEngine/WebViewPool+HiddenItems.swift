#if canImport(UIKit)
import BrowserCore
import UIKit
import WebKit

/// One Hide Distracting Items session on one page. It keeps what it was started for (the tab's
/// web view, its site, private or not, and the private session and Clear History marks then),
/// so what it hid is kept where it was picked, never where the window happens to be at the end.
@MainActor
public final class HiddenItemsSession {
    public let site: String
    public let isPrivate: Bool
    weak var webView: WKWebView?
    let privateMark: Int
    let siteMark: Int
    let linkPreviews: Bool
    /// The page's scroll lock went with an item hidden this session.
    var unlocksScroll = false
    /// Items hidden this session, so far.
    public var hiddenCount: Int { picked.count }
    /// Their selectors, as the page reported them: kept even if the page is gone by Done.
    private(set) var picked: [String] = []
    fileprivate(set) var isOpen = true

    init(site: String, isPrivate: Bool, webView: WKWebView, privateMark: Int, siteMark: Int) {
        self.site = site
        self.isPrivate = isPrivate
        self.webView = webView
        self.privateMark = privateMark
        self.siteMark = siteMark
        linkPreviews = webView.allowsLinkPreview
    }

    fileprivate func noteHidden(_ selector: String, unlocks: Bool) {
        if !picked.contains(selector) { picked.append(selector) }
        unlocksScroll = unlocksScroll || unlocks
    }
}

// MARK: - Hide Distracting Items (HiddenItems)

extension WebViewPool {
    /// How many items the tab's site has hidden, for the tab's kind.
    public func hiddenItemCount(for tab: Tab) -> Int {
        guard let site = NavigationRules.siteKey(for: tab.url) else { return 0 }
        return hiddenItemsChoices(isPrivate: tab.isPrivate).count(for: site)
    }

    /// The sites' hidden items changed (a pick kept, Show Hidden Items, another window, the stored
    /// copy read after launch, Clear History and Data): every web view's next page gets them, and
    /// the open pages of a changed site take them now, without a reload (items coming back fade
    /// in over `hiddenItemsReturnFade`).
    public func hiddenItemsChoicesDidChange() {
        let current = [false: hiddenItemsChoices(isPrivate: false), true: hiddenItemsChoices(isPrivate: true)]
        guard current != appliedHiddenItems else { return }
        let before = appliedHiddenItems
        appliedHiddenItems = current
        rebuildHiddenItemsScripts()
        let fade = Int((hiddenItemsReturnFade * 1000).rounded())
        for (tab, webView) in tabWebViews {
            guard let site = NavigationRules.siteKey(for: webView.url), let now = current[tab.isPrivate] else { continue }
            let list = now.sites[site] ?? []
            guard list != (before[tab.isPrivate]?.sites[site] ?? []) else { continue }
            webView.evaluateJavaScript(HiddenItems.setSource(list, fade: fade), in: nil, in: UserScripts.world) { _ in }
        }
    }

    /// Starts picking on the tab's page: its links, buttons and long presses stand still and a tap
    /// hides the item under it. Nil when the page can't be picked on (no page, no site, the
    /// script couldn't run).
    public func beginHidingItems(on tab: Tab, look: HiddenItemsLook) async -> HiddenItemsSession? {
        guard let webView = webView(for: tab), let site = NavigationRules.siteKey(for: webView.url) else { return nil }
        let session = HiddenItemsSession(
            site: site, isPrivate: tab.isPrivate, webView: webView, privateMark: privateSessionMark, siteMark: siteSettingsMark
        )
        // No link menu on a long press while picking: the press is a pick.
        webView.allowsLinkPreview = false
        let answer = try? await webView.callAsyncJavaScript(
            HiddenItems.beginBody(look), arguments: [:], in: nil, contentWorld: UserScripts.world
        )
        guard let pageSite = answer as? String, pageSite == site else {
            webView.allowsLinkPreview = session.linkPreviews
            session.isOpen = false
            return nil
        }
        return session
    }

    /// Waits for the next tap: what it hid, or a refusal. Nil once picking ended (Done, Cancel,
    /// the page went away).
    public func nextHiddenItem(in session: HiddenItemsSession) async -> HiddenItemPick? {
        guard session.isOpen, let webView = session.webView else { return nil }
        let answer = try? await webView.callAsyncJavaScript(
            HiddenItems.nextBody, arguments: [:], in: nil, contentWorld: UserScripts.world
        )
        guard let result = answer as? [String: Any] else { return nil }
        if result["refused"] as? Bool == true { return session.isOpen ? .refused : nil }
        guard let selector = result["selector"] as? String else { return nil }
        let unlocks = result["unlock"] as? Bool ?? false
        // A pick that arrives as the session closes still went on the page: it is kept too.
        session.noteHidden(selector, unlocks: unlocks)
        return session.isOpen ? .hidden(selector: selector, unlocksScroll: unlocks) : nil
    }

    /// Ends picking. `keep`: what was hidden stays hidden and is remembered for the site (in the
    /// store of the kind of tab it was picked in, while its session and the site choices are
    /// the ones it began with); otherwise it all comes back. Returns how many items were kept.
    @discardableResult
    public func endHidingItems(_ session: HiddenItemsSession, keep: Bool) async -> Int {
        guard session.isOpen else { return 0 }
        session.isOpen = false
        var fromPage: [[String: Any]] = []
        if let webView = session.webView {
            webView.allowsLinkPreview = session.linkPreviews
            // The page restores what Cancel brings back (or settles what Done keeps) and answers
            // what it hid; a page already gone answers nothing. Kept: the session's own list and
            // the page's answer together (a pick whose reply was still on its way).
            let answer = try? await webView.evaluateJavaScript(
                HiddenItems.endSource(keep: keep), in: nil, contentWorld: UserScripts.world
            )
            fromPage = answer as? [[String: Any]] ?? []
        }
        for record in fromPage {
            guard let selector = record["selector"] as? String else { continue }
            session.noteHidden(selector, unlocks: record["unlock"] as? Bool ?? false)
        }
        let kept = session.picked
        guard keep, !kept.isEmpty else { return 0 }
        guard session.siteMark == siteSettingsMark, !session.isPrivate || session.privateMark == privateSessionMark else {
            return 0
        }
        let store = hiddenItemsStore(isPrivate: session.isPrivate)
        var list = store.choices.sites[session.site] ?? []
        list.removeAll { $0 == HiddenItemsChoices.unlockScroll }
        list += kept.filter { !list.contains($0) }
        if session.unlocksScroll || store.choices.sites[session.site]?.contains(HiddenItemsChoices.unlockScroll) == true {
            list.append(HiddenItemsChoices.unlockScroll)
        }
        store.setItems(list, forSite: session.site)
        hiddenItemsChoicesDidChange()
        return kept.count
    }

    /// Show Hidden Items: the tab's site shows everything again (in private tabs, for the private
    /// session only).
    public func showHiddenItems(on tab: Tab) {
        guard let site = NavigationRules.siteKey(for: tab.url) else { return }
        hiddenItemsStore(isPrivate: tab.isPrivate).setItems([], forSite: site)
        hiddenItemsChoicesDidChange()
    }
}
#endif
