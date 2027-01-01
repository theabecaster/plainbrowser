#if canImport(UIKit)
import BrowserCore
import Foundation
import Observation
import PerfSignposts
import UIKit
import WebKit

/// One page of a tab's back or forward list: a row of the long-press menu on Back or Forward.
public struct HistoryStep: Sendable, Equatable {
    public let title: String
    public let url: URL
    /// Steps from the page on screen: -1 is the page Back opens, 1 the one Forward opens.
    public let offset: Int
    /// WebKit keeps one object per entry, so a pick never opens another entry that came to sit at
    /// the same offset, even one with the same address.
    let entry: ObjectIdentifier
}

public enum TabTier: Sendable, Equatable {
    /// Has a running web view: visible, or one of the most recent tabs.
    case live
    /// Keeps its web view, but WebKit suspends it (`inactiveSchedulingPolicy = .suspend`).
    case suspended
    /// No web view. Holds `interactionState` and sessionStorage; restores on attach.
    case discarded
}

/// What the address bar shows about the connection.
public enum SecurityState: Sendable, Equatable {
    /// No page, or an internal one (`about:blank`).
    case none
    /// HTTPS, and every resource on the page came over HTTPS.
    case secure
    /// HTTP, or HTTPS with insecure resources mixed in.
    case notSecure
    /// The user chose to visit past a certificate error.
    case certificateBypassed
}

/// For the shell's error page.
public struct LoadError: Sendable, Equatable {
    public let url: URL?
    public let code: Int
    public let domain: String
    public let message: String
    /// In the user's terms.
    public let failure: LoadFailure
}

/// Tells whether a thumbnail is still of the page its tab shows.
struct ShownPage: Equatable {
    /// Nil until a page is known.
    let url: URL?
    /// `Tab.documentCount` when it showed. Nil for a post, which is not the web view's page.
    let document: Int?

    /// The same document stays one page when it changes its own address (`pushState`), and so does
    /// the same address loaded again.
    func isOther(than page: ShownPage) -> Bool {
        guard let url, let other = page.url, url != other else { return false }
        return document == nil || document != page.document
    }
}

/// One tab. The shell's `TabStore` owns it; the `WebViewPool` owns its web view.
///
/// Observed properties change at most a few times per navigation. Progress changes every few
/// frames, so it is kept out of observation and delivered through `onProgress`.
@Observable
public final class Tab: Identifiable {
    public let id: UUID
    /// The tab whose page opened this one (popup, `window.open`, `target=_blank`).
    public let openerID: UUID?
    /// Its pages use a separate non-persistent website data store shared by every private tab, and
    /// nothing about it is written to disk.
    public let isPrivate: Bool
    /// The profile whose website data store the tab's pages use (unless private). A link or a popup
    /// it opens is the same profile's.
    public let profileID: ProfileID

    public internal(set) var url: URL?
    /// The address of a load asked for in a tab with no address that has not reached its web view:
    /// it waits for the saved session cookies (`WebViewPool.holdForCookies`) or a restore. The tab
    /// counts as loading meanwhile (`EngineTabs.isEmpty`), so nothing takes it for an untouched tab
    /// and drops it. Nil once the load went out or was dropped, whatever address the tab showed
    /// meanwhile (a warm web view's own).
    public internal(set) var askedURL: URL?
    /// The token of the asked load still waiting to go out (`WebViewPool.performAskedLoad`).
    @ObservationIgnored var askedLoad: UUID?
    /// Set while a main-frame navigation has not committed: the address of the page the tab still
    /// shows (`.some(nil)` for none). `url` is already the destination.
    var uncommittedFrom: URL??
    /// The address to save for the tab: while a navigation has not committed, the page it still
    /// shows. That navigation may fail, be stopped or become a download, and a tab restored from
    /// its address would load it again.
    public var savedURL: URL? { uncommittedFrom ?? url }
    public internal(set) var title = ""
    public internal(set) var isLoading = false
    public internal(set) var canGoBack = false
    public internal(set) var canGoForward = false
    public internal(set) var security = SecurityState.none
    public internal(set) var tier = TabTier.discarded
    /// Decided when the current page's navigation started.
    public internal(set) var contentMode = ContentMode.mobile
    /// Cleared when the next navigation starts.
    public internal(set) var loadError: LoadError?
    /// Counts the main-frame loads that failed, so a failure is seen even when its start and end
    /// reach the shell in one observation (the error page's Try Again).
    public internal(set) var loadFailures = 0
    /// Bumped when a new thumbnail is stored; read it with `WebViewPool.thumbnail(for:)`.
    public internal(set) var thumbnailRevision = 0
    /// The page the stored thumbnail is of. Nil when the tab has none.
    @ObservationIgnored var thumbnailPage: ShownPage?
    /// Counts the documents the tab's web views committed (`ShownPage`).
    @ObservationIgnored var documentCount = 0
    /// A form result is waiting (restored with Don't Send, or its page's process ended): history is
    /// back but the page is not loaded, and nothing sends the form on its own; `reload()` does.
    public internal(set) var isAwaitingResubmit = false
    /// 1 is 100%. Remembered per site.
    public internal(set) var pageZoom = PageZoom.actualSize
    /// A PDF WebKit shows inline.
    public internal(set) var isPDF = false
    /// In the page or one of its frames.
    public internal(set) var isPlayingMedia = false
    /// Something plays that the user can hear: not muted, volume above zero (a player the page's
    /// scripts can't see counts). The private lock waits only for this
    /// (`FixedChoices.privateLockWaitsForMedia`).
    public internal(set) var isPlayingAudibly = false
    public internal(set) var isInPictureInPicture = false
    /// The page, or a video in it.
    public internal(set) var isFullscreen = false
    /// The page is using the camera or microphone.
    public internal(set) var isCapturingMedia = false
    public internal(set) var darkPages = DarkPagesState.inactive
    /// The way `darkPages` speaks of: toward dark while the page shows in dark colors, toward light
    /// in light.
    public internal(set) var pageTheme = PageAppearance.dark
    /// The token of the document `darkPages` was reported by, so a delayed action can tell it is
    /// still the same page. Nil until the page reports.
    public internal(set) var darkPagesDocument: String?
    /// The page's ground when its colors changed after it showed, with no reload; nil otherwise.
    /// WebKit keeps the color it fills the status bar's area with from before such a change (white
    /// over a page gone dark), so on a phone the shell draws that area itself (docs/decisions.md,
    /// "The status area over a page darkened in place").
    public internal(set) var statusGround: UIColor?
    /// Nil until recognized (`PageTranslation`), or when it can't be told.
    public internal(set) var pageLanguage: Locale.Language?
    /// Set only when the page is in a language the user doesn't read and the device can translate
    /// it.
    public internal(set) var translationTarget: Locale.Language?
    /// Package tracking codes on the page (strong forms only), found when its language is checked;
    /// never in a private tab.
    public internal(set) var pagePackageCodes: [PackageCode] = []
    /// The document those codes were read from: the menu offers them only there, never on an
    /// address a failed load left in the bar.
    public internal(set) var pagePackageCodesURL: URL?
    public internal(set) var translation = TranslationState.original
    /// The trackers Plain blocked on the page on screen. Memory only; empty again when the next
    /// page commits.
    public internal(set) var blockedTrackers = PageTrackers()
    /// The tab's page is its post frame, not a page in the tab's own web view. False once the user
    /// goes on to the full site; true again when Back returns to the frame.
    public internal(set) var showsPostFrame = false
    /// The shared post this tab was opened for (`WebViewPool.framePost`).
    @ObservationIgnored public internal(set) var postFrame: PostFrame?
    /// The posts to show as the website in this tab (`PostViewRules.websiteKey`): after Show
    /// Website, and after a real page took the place of a post the platform would not show. Memory
    /// only, kept with the tab, not its web view, which may be discarded.
    @ObservationIgnored var postViewWebsiteWanted: Set<String> = []
    /// The load in this tab is a link from outside Plain, until the user navigates in the tab: it
    /// and its redirects load the real page, never Post View
    /// (`PostViewRules.Navigation.isFromOutside`).
    @ObservationIgnored var arrivedFromOutside = false
    /// The post whose open Post View put in History, until the tab's next reported page: Show
    /// Website's load of that very post is the same open, not a second visit. On the tab, not its
    /// slot, so a slot discarded meanwhile keeps it.
    @ObservationIgnored var postViewVisited: String?

    /// The pool never discards such a tab, and the shell must not archive or close it
    /// automatically.
    public var isBusy: Bool {
        isPlayingMedia || isInPictureInPicture || isFullscreen || isCapturingMedia
            || (pool?.downloads.hasActiveDownload(fromTab: id) ?? false)
    }

    /// As the page menu shows it, for example 115.
    public var zoomPercent: Int { PageZoom.percent(pageZoom) }
    public var canZoomIn: Bool { PageZoom.zoomedIn(from: pageZoom) != nil }
    public var canZoomOut: Bool { PageZoom.zoomedOut(from: pageZoom) != nil }

    /// From 0 to 1. Not observed: read it from `onProgress`.
    @ObservationIgnored public internal(set) var progress: Double = 0
    /// On the main thread.
    @ObservationIgnored public var onProgress: ((Double) -> Void)?
    /// Called on the main thread when a main-frame load ends on a page not reported before (a new
    /// back-forward item): what history records. A reload, a load that failed or stopped before
    /// committing, and a restored page report nothing.
    @ObservationIgnored public var onVisit: ((URL, String?) -> Void)?
    /// The title of the page `onVisit` reported last arrived or changed.
    @ObservationIgnored public var onVisitTitleChange: ((URL, String) -> Void)?
    /// Called on the main thread when trackers the page had not had are blocked on it, with the
    /// page's host and when the page reported them. The shell never records a private tab's.
    @ObservationIgnored public var onTrackersBlocked: ((_ pageHost: String, _ trackers: [String], _ blockedAt: Date) -> Void)?

    @ObservationIgnored weak var pool: WebViewPool?
    /// What a discarded tab restores from.
    @ObservationIgnored var restoration: TabRestorationState?
    /// The current page came from a form submission (POST).
    @ObservationIgnored var isFormResult = false
    /// Loads held back while `isAwaitingResubmit` because they would have sent the form again:
    /// WebKit's own load of the history item when the page's process comes up. Tests count them.
    @ObservationIgnored var heldFormResends = 0
    /// The link this tab shows as its address, loading nothing, until a late app check answers
    /// (`holdForApp`).
    @ObservationIgnored var appLinkHold: URL?
    /// Counts the navigations started in this tab, by Plain or by the page. Work that waited on
    /// something compares it to tell the tab moved on meanwhile.
    @ObservationIgnored public internal(set) var navigationCount = 0
    /// The tab is in no list (the post viewer's page): nothing of it is written to disk until
    /// `WebViewPool.adoptDetached`.
    @ObservationIgnored public internal(set) var isDetached = false
    /// `restoration` holds only the address: the full state is in the tab's saved file, read off
    /// the main thread when the tab first gets a web view.
    @ObservationIgnored var readsSavedState = false
    /// The pair this tab keeps translating with, page after page, until Show Original
    /// (`FixedChoices.translationFollowsTab`).
    @ObservationIgnored var followsTranslation: (source: Locale.Language, target: Locale.Language)?

    init(
        id: UUID, openerID: UUID?, isPrivate: Bool = false, profileID: ProfileID = Profile.defaultID, pool: WebViewPool,
        restoring state: TabRestorationState?
    ) {
        self.id = id
        self.openerID = openerID
        self.isPrivate = isPrivate
        self.profileID = profileID
        self.pool = pool
        restoration = state
        if let state {
            url = state.url
            title = state.title
            isFormResult = state.isFormResult
            // A thumbnail on disk was taken of the saved page, as far as anything still tells.
            thumbnailPage = ShownPage(url: state.url, document: documentCount)
        }
    }

    /// The page the tab shows, as its card names it: a post, not the page still under it.
    var shownPage: ShownPage {
        if showsPostFrame { return ShownPage(url: url, document: nil) }
        // Discarded: the page it comes back to.
        guard let slot = pool?.slot(for: self) else { return ShownPage(url: restoration?.url, document: documentCount) }
        return ShownPage(url: slot.shownURL, document: documentCount)
    }

    // MARK: Commands

    public func load(_ url: URL) {
        pool?.load(url, in: self)
    }

    /// The load just started is a link from outside Plain (another app, a widget, Shortcuts,
    /// Spotlight, Handoff). Call it after the load: every navigation the user starts clears it.
    public func markArrivedFromOutside() {
        arrivedFromOutside = true
    }

    public func goBack() {
        // Post View over the page its link was tapped on: that page, as it was.
        if postViewCoversPage { return pool?.leavePostView(in: self) ?? () }
        pool?.userNavigated(in: self)
        pool?.performUserLoad(in: self) { $0.goBack() != nil }
    }

    public func goForward() {
        pool?.userNavigated(in: self)
        pool?.performUserLoad(in: self) { $0.goForward() != nil }
    }

    /// The pages Back (or Forward) can reach, nearest first. Empty for a tab without a web view (it
    /// has no list yet).
    public func historySteps(forward: Bool, limit: Int = FixedChoices.historyMenuLimit) -> [HistoryStep] {
        guard let list = pool?.existingWebView(for: self)?.backForwardList else { return [] }
        let items = forward ? Array(list.forwardList.prefix(limit)) : Array(list.backList.reversed().prefix(limit))
        return items.enumerated().map { index, item in
            HistoryStep(
                title: item.title ?? "", url: item.url, offset: forward ? index + 1 : -(index + 1),
                entry: ObjectIdentifier(item)
            )
        }
    }

    /// Nothing when the list changed since it was read: the row named one page, and a different one
    /// must never open.
    public func go(to step: HistoryStep) {
        pool?.userNavigated(in: self)
        pool?.performUserLoad(in: self) { webView in
            guard let item = webView.backForwardList.item(at: step.offset), ObjectIdentifier(item) == step.entry,
                  item.url == step.url else { return false }
            return webView.go(to: item) != nil
        }
    }

    /// Restores a discarded tab first.
    public func reload() {
        pool?.endAppLinkWait(of: self)
        pool?.reload(self)
    }

    /// Pull to refresh's reload: the page comes back at its top. WebKit's reload puts a page back
    /// where it last kept its place, which after a quick drag up from part way down is that place
    /// (docs/decisions.md, "A pull to refresh lands at the top").
    public func reloadAtTop() {
        pool?.endAppLinkWait(of: self)
        pool?.reloadAtTop(self)
    }

    /// WebKit's reload from the origin, which asks the server again for the page and everything on
    /// it (`no-cache`) instead of revalidating what it keeps. A discarded tab is restored first.
    public func reloadFromOrigin() {
        pool?.endAppLinkWait(of: self)
        pool?.reloadFromOrigin(self)
    }

    /// The page still under a load that failed before it committed (WebKit keeps showing it behind
    /// the error page), or nil.
    public var pageUnderFailedLoad: URL? {
        guard let error = loadError, let url = pool?.existingWebView(for: self)?.url, url != error.url else { return nil }
        return url
    }

    /// Leaves a failed load's error page for the page still under it, as Stop before commit does
    /// (docs/state-rules.md §7); nothing loads again. The content rules were set for the failed
    /// destination when it started, so they are set for the page shown again.
    public func leaveFailedLoad() {
        guard let url = pageUnderFailedLoad else { return }
        pool?.reapplyContentRules(for: self, mainFrameURL: url)
        set(\.url, url)
        set(\.loadError, nil)
    }

    /// How many times the person stopped this tab's load: a picture held over the page keeps
    /// standing rather than give way to a page stopped before it painted.
    @ObservationIgnored public private(set) var stopCount = 0

    /// A load that never began, even when asked: the tab shows a timed-out load's error page, never
    /// a white page.
    public func failToStart() {
        let url = savedURL
        set(\.loadError, LoadError(NSError(
            domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: url.map { [NSURLErrorFailingURLErrorKey: $0] } ?? [:]
        )))
    }

    public func stopLoading() {
        stopCount &+= 1
        // The frame's embed is not the tab's load to stop: the bar stops waiting on it.
        if showsPostFrame { return postFrame?.stopWaiting() ?? () }
        pool?.endAppLinkWait(of: self)
        pool?.dropAskedLoad(in: self)
        pool?.existingWebView(for: self)?.stopLoading()
        pool?.stopAsked(in: self)
    }

    /// Remembered for the site and applied by reloading. Nil returns the site to the automatic
    /// choice.
    public func setContentModeOverride(_ mode: ContentMode?) {
        pool?.setContentModeOverride(mode, for: self)
    }

    /// Asks WebKit whether anything plays and updates `isPlayingMedia`. The flags follow the page's
    /// play and pause events; call this before an automatic rule (archive, close) acts, so players
    /// the page never put in its document count too.
    public func refreshMediaState() async {
        await pool?.slot(for: self)?.refreshMediaPlayback()
    }

    /// As this tab's kind of tab sees them (a private tab: the session's own choices over the
    /// regular ones).
    public var pageAppearanceChoices: PageAppearanceChoices {
        pool?.pageAppearanceChoices(isPrivate: isPrivate) ?? PageAppearanceChoices()
    }

    /// The host without `www.`, nil for a page that is not on a site.
    public var siteKey: String? { NavigationRules.siteKey(for: url) }

    /// Nil: follow the default. Applied to the pages on screen at once without a reload; returns
    /// once they drew it, for the shell's crossfade.
    @discardableResult
    public func setPageAppearance(_ appearance: PageAppearance?, source: String = "menu") async -> Bool {
        await pool?.setPageAppearance(appearance, for: self, source: source) ?? false
    }

    /// Into `translationTarget`, on the device. The system may first ask to download the languages.
    /// Later pages of this tab in the same language are translated too, until `showOriginal()`.
    public func translate() {
        pool?.translate(self)
    }

    /// The page's own text back at once, without a reload.
    public func showOriginal() {
        pool?.showOriginal(self)
    }

    /// One step larger (`FixedChoices.pageZoomSteps`), remembered for the site.
    public func zoomIn() {
        if let zoom = PageZoom.zoomedIn(from: pageZoom) { pool?.setPageZoom(zoom, for: self) }
    }

    public func zoomOut() {
        if let zoom = PageZoom.zoomedOut(from: pageZoom) { pool?.setPageZoom(zoom, for: self) }
    }

    /// Back to 100%; the site forgets its zoom.
    public func resetZoom() {
        pool?.setPageZoom(PageZoom.actualSize, for: self)
    }

    /// The system find bar (`UIFindInteraction`) over this tab's page. Matches scroll into view
    /// clear of the insets the shell set with `WebViewPool.setInsets`. Does nothing for a tab
    /// without a page on screen.
    public func beginFind() {
        pool?.beginFind(in: self)
    }

    /// Downloads the page's own file into the downloads folder through the normal download path.
    /// Meant for PDF tabs (`isPDF`); works for any page URL.
    public func saveToDownloads() {
        guard let url else { return }
        Signposts.signposter.emitEvent(Signposts.savePage)
        pool?.startDownload(url, from: self)
    }

    /// For session restore. Live tabs read it from their web view; discarded tabs return what they
    /// hold.
    public func restorationState() async -> TabRestorationState {
        await pool?.restorationState(for: self)
            ?? TabRestorationState(url: url, title: title, interactionState: nil, sessionStorage: nil)
    }

    // MARK: Updates from the engine (only assign on change, so observers are not invalidated)

    func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<Tab, Value>, _ value: Value) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    func resetMediaState() {
        set(\.isPlayingMedia, false)
        set(\.isPlayingAudibly, false)
        PageAudio.setHeard(false, by: id)
        set(\.isInPictureInPicture, false)
        set(\.isFullscreen, false)
        set(\.isCapturingMedia, false)
    }

    func setProgress(_ value: Double) {
        guard value != progress else { return }
        progress = value
        onProgress?(value)
    }
}
#endif
