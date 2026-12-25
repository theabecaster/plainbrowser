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
    /// The history entry itself (WebKit keeps one object per entry), so a pick never opens
    /// another entry that came to sit at the same offset, even one with the same address.
    let entry: ObjectIdentifier
}

/// How much a tab costs right now (docs/plan.md, "Engine rules" 2).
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

/// A main-frame load that failed, for the shell's error page.
public struct LoadError: Sendable, Equatable {
    public let url: URL?
    public let code: Int
    public let domain: String
    public let message: String
    /// What went wrong in the user's terms, for the error page's sentence.
    public let failure: LoadFailure
}

/// One tab. The shell's `TabStore` owns it; the `WebViewPool` owns its web view.
///
/// Observed properties change at most a few times per navigation. Progress changes every few
/// frames, so it is kept out of observation and delivered through `onProgress` instead
/// (docs/plan.md, "Models").
@Observable
public final class Tab: Identifiable {
    public let id: UUID
    /// The tab whose page opened this one (popup, `window.open`, `target=_blank`).
    public let openerID: UUID?
    /// A private tab: its pages use a separate non-persistent website data store shared by every
    /// private tab, and nothing about it is written to disk (state files, thumbnails, per-site
    /// choices).
    public let isPrivate: Bool
    /// The profile whose website data store the tab's pages use (unless private). A link or a
    /// popup it opens is the same profile's.
    public let profileID: ProfileID

    public internal(set) var url: URL?
    /// The address of a load asked for in a tab with no address that has not reached its web view:
    /// it waits for the saved session cookies (`WebViewPool.holdForCookies`, at most
    /// `EngineChoices.sessionCookiesWait`) or a restore. The tab is not empty and is loading
    /// meanwhile (`EngineTabs.isEmpty`), so nothing takes it for an untouched tab and drops it.
    /// Nil once the load went out (the web view has its address from there) or was dropped (Stop,
    /// a discard, a close), whatever address the tab showed meanwhile (a warm web view's own).
    public internal(set) var askedURL: URL?
    /// The token of the asked load still waiting to go out (`WebViewPool.performAskedLoad`).
    @ObservationIgnored var askedLoad: UUID?
    /// Set while a main-frame navigation has not committed: the address of the page the tab still
    /// shows (`.some(nil)` for none). `url` is already the destination.
    var uncommittedFrom: URL??
    /// The address to save for the tab: `url`, or the page it still shows while a navigation has
    /// not committed. That navigation may fail, be stopped or become a download, and a tab
    /// restored from its address would load it again (docs/feedback.md, 2026-12-06).
    public var savedURL: URL? { uncommittedFrom ?? url }
    public internal(set) var title = ""
    public internal(set) var isLoading = false
    public internal(set) var canGoBack = false
    public internal(set) var canGoForward = false
    public internal(set) var security = SecurityState.none
    public internal(set) var tier = TabTier.discarded
    /// The mode the current page was loaded in, decided when its navigation started.
    public internal(set) var contentMode = ContentMode.mobile
    /// The last main-frame load error, cleared when the next navigation starts.
    public internal(set) var loadError: LoadError?
    /// Counts the main-frame loads that failed, so a failure is seen even when its start and end
    /// reach the shell in one observation (the error page's Try Again).
    public internal(set) var loadFailures = 0
    /// Bumped when a new thumbnail is stored; read it with `WebViewPool.thumbnail(for:)`.
    public internal(set) var thumbnailRevision = 0
    /// A form result is waiting (restored with Don't Send, or its page's process ended): history
    /// is back but the page is not loaded, and nothing sends the form on its own. The shell shows
    /// "Reload to send the form again"; `reload()` sends it.
    public internal(set) var isAwaitingResubmit = false
    /// The page's zoom (1 is 100%), remembered per site. Change it with `zoomIn()`, `zoomOut()`
    /// and `resetZoom()`.
    public internal(set) var pageZoom = PageZoom.actualSize
    /// The page is a PDF WebKit shows inline. The page menu offers "Save PDF to Files"
    /// (`saveToDownloads()`).
    public internal(set) var isPDF = false
    /// Audio or video is playing in the page or one of its frames.
    public internal(set) var isPlayingMedia = false
    /// Audio or video plays that the user can hear: not muted, volume above zero (a player the
    /// page's scripts can't see counts). A muted autoplay video plays but is not heard. The
    /// private lock waits only for this (`FixedChoices.privateLockWaitsForMedia`).
    public internal(set) var isPlayingAudibly = false {
        didSet { PageAudio.setSounding(isPlayingAudibly, by: id) }
    }
    /// A video from this page is in picture in picture.
    public internal(set) var isInPictureInPicture = false
    /// The page, or a video in it, is fullscreen.
    public internal(set) var isFullscreen = false
    /// The page is using the camera or microphone.
    public internal(set) var isCapturingMedia = false
    /// What page appearance does on the page now: nothing (not a web page, or not judged yet),
    /// the site's own design, Plain's conversion, off for this site by the user's choice, or
    /// available (the page could be converted, nothing is chosen).
    public internal(set) var darkPages = DarkPagesState.inactive
    /// The way `darkPages` speaks of: toward dark while the page shows in dark colors, toward
    /// light in light. `.available` there suggests Dark, here Light.
    public internal(set) var pageTheme = PageAppearance.dark
    /// The token of the document `darkPages` was reported by, so a delayed action (the
    /// suggestion) can tell it is still the same page. Nil until the page reports.
    public internal(set) var darkPagesDocument: String?
    /// The page's ground while its colors changed after it showed (Page Appearance chosen over it
    /// or Plain's appearance changed, no reload), nil otherwise. WebKit keeps the color it fills
    /// the status bar's area with from before such a change (white over a page gone dark), so on
    /// a phone the shell draws that area in this color itself (docs/decisions.md, "The status area
    /// over a page darkened in place"). A page as it loads gets WebKit's own fill.
    public internal(set) var statusGround: UIColor?
    /// The page's language once recognized (`PageTranslation`); nil until then, or when it can't
    /// be told.
    public internal(set) var pageLanguage: Locale.Language?
    /// What Translate Page would translate into: set only when the page is in a language the user
    /// doesn't read and the device can translate it. Nil leaves the page menu item out.
    public internal(set) var translationTarget: Locale.Language?
    /// Package tracking codes on the page (strong forms only, tracking-codes §7.4), found in its
    /// text when its language is checked; never in a private tab. The page menu's Save Package.
    public internal(set) var pagePackageCodes: [PackageCode] = []
    /// The document those codes were read from: the menu offers them only on that page, never
    /// on an address a failed load left in the bar.
    public internal(set) var pagePackageCodesURL: URL?
    /// Whether the page shows its own text, a translation on its way, or a translation.
    public internal(set) var translation = TranslationState.original
    /// The trackers Plain blocked on the page on screen (the Privacy Report's page section).
    /// Memory only; empty again when the next page commits.
    public internal(set) var blockedTrackers = PageTrackers()
    /// The tab's page is its post frame (`PostFrame`): the platform's embed under Plain's
    /// header, not a page in the tab's own web view. False once the user goes on to the full
    /// site; true again when Back returns to the frame.
    public internal(set) var showsPostFrame = false
    /// The shared post this tab was opened for, while it has one (`WebViewPool.framePost`).
    @ObservationIgnored public internal(set) var postFrame: PostFrame?
    /// The posts the user asked to see as the website in this tab (`PostViewRules.websiteKey`):
    /// Show Website, and the real page that took the place of a post the platform would not
    /// show. Memory only, kept with the tab (not its web view, which may be discarded): a new
    /// tab, or another post, shows Post View again.
    @ObservationIgnored var postViewWebsiteWanted: Set<String> = []
    /// The load in this tab is a link from outside Plain (`markArrivedFromOutside`), until the
    /// user navigates in the tab: it and its redirects load the real page, never Post View
    /// (`PostViewRules.Navigation.isFromOutside`).
    @ObservationIgnored var arrivedFromOutside = false
    /// The post (`PostViewRules.websiteKey`) whose open Post View put in History, until the
    /// tab's next reported page: Show Website's load of that very post is the same open, not a
    /// second visit. On the tab, not its slot, so a slot discarded meanwhile keeps it.
    @ObservationIgnored var postViewVisited: String?

    /// Playing, in picture in picture, fullscreen, capturing or downloading. The pool never
    /// discards such a tab, and the shell must not archive or close it automatically.
    public var isBusy: Bool {
        isPlayingMedia || isInPictureInPicture || isFullscreen || isCapturingMedia
            || (pool?.downloads.hasActiveDownload(fromTab: id) ?? false)
    }

    /// The zoom as the page menu shows it, for example 115.
    public var zoomPercent: Int { PageZoom.percent(pageZoom) }
    public var canZoomIn: Bool { PageZoom.zoomedIn(from: pageZoom) != nil }
    public var canZoomOut: Bool { PageZoom.zoomedOut(from: pageZoom) != nil }

    /// Load progress from 0 to 1. Not observed: read it from `onProgress`.
    @ObservationIgnored public internal(set) var progress: Double = 0
    /// Called on the main thread whenever `progress` changes.
    @ObservationIgnored public var onProgress: ((Double) -> Void)?
    /// Called on the main thread when a main-frame load ends on a page not reported before (a new
    /// back-forward item), with its address and title: what history records. A reload, a load
    /// that failed or stopped before committing, and a restored page report nothing.
    @ObservationIgnored public var onVisit: ((URL, String?) -> Void)?
    /// Called when the title of the page `onVisit` reported last arrives or changes.
    @ObservationIgnored public var onVisitTitleChange: ((URL, String) -> Void)?
    /// Called on the main thread when trackers the page had not had are blocked on it, with the
    /// page's host and when the page reported them: what the Privacy Report's last 30 days record
    /// (never for a private tab: the shell decides).
    @ObservationIgnored public var onTrackersBlocked: ((_ pageHost: String, _ trackers: [String], _ blockedAt: Date) -> Void)?

    @ObservationIgnored weak var pool: WebViewPool?
    /// What a discarded tab restores from.
    @ObservationIgnored var restoration: TabRestorationState?
    /// The current page came from a form submission (POST).
    @ObservationIgnored var isFormResult = false
    /// Loads that would have sent the form again while `isAwaitingResubmit`, held back: WebKit's
    /// own load of the history item when the page's process comes up. Tests count them.
    @ObservationIgnored var heldFormResends = 0
    /// The link this tab shows as its address, loading nothing, until a late app check answers
    /// (`holdForApp`).
    @ObservationIgnored var appLinkHold: URL?
    /// What its document has used up of the frameless icon's offers. Nil until one came with Plain running.
    @ObservationIgnored public var framelessPage = FramelessOffers.Page()
    /// Counts the navigations started in this tab: a load from Plain, Back, Forward, and every
    /// main-frame page navigation (a tapped link, a script's, a redirect). Work that waited on
    /// something compares it to tell the tab moved on meanwhile.
    @ObservationIgnored public internal(set) var navigationCount = 0
    /// The tab is in no list (the post viewer's page, `WebViewPool.makeDetachedTab`): nothing of
    /// it is written to disk (no state file, no thumbnail) until `WebViewPool.adoptDetached`.
    @ObservationIgnored public internal(set) var isDetached = false
    /// `restoration` holds only the address: the full state (history, scroll, sessionStorage) is
    /// in the tab's saved file, read off the main thread when the tab first gets a web view.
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
        }
    }

    // MARK: Commands

    public func load(_ url: URL) {
        pool?.load(url, in: self)
    }

    /// The load just started in this tab is a link from outside Plain (another app, a widget,
    /// Shortcuts, Spotlight, Handoff). Call it after the load: every navigation the user starts
    /// clears it.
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

    /// The pages Back (or Forward) can reach, nearest first, at most `limit`: what a long press on
    /// the button lists, as in Safari. Empty for a tab without a web view (it has no list yet).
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

    /// Goes to `step`, a pick from the long-press list. Nothing when the list changed since it
    /// was read (a navigation or `pushState` moved the pages): the row named one page, and a
    /// different one must never open.
    public func go(to step: HistoryStep) {
        pool?.userNavigated(in: self)
        pool?.performUserLoad(in: self) { webView in
            guard let item = webView.backForwardList.item(at: step.offset), ObjectIdentifier(item) == step.entry,
                  item.url == step.url else { return false }
            return webView.go(to: item) != nil
        }
    }

    /// Reloads, restoring a discarded tab first.
    public func reload() {
        pool?.endAppLinkWait(of: self)
        pool?.reload(self)
    }

    /// Pull to refresh's reload: the page comes back at its top, where the pull started. WebKit's
    /// reload puts a page back where it last kept its place, which after a quick drag up from
    /// part way down is that place, not the top (docs/decisions.md, "A pull to refresh lands at
    /// the top").
    public func reloadAtTop() {
        pool?.endAppLinkWait(of: self)
        pool?.reloadAtTop(self)
    }

    /// Reload Without Cache (docs/decisions.md, "Reload in the pill"): WebKit's reload from the
    /// origin, which asks the server again for the page and everything on it (`no-cache`) instead
    /// of revalidating what it keeps. A discarded tab is restored first.
    public func reloadFromOrigin() {
        pool?.endAppLinkWait(of: self)
        pool?.reloadFromOrigin(self)
    }

    /// The page still under a load that failed before it committed (WebKit keeps showing it
    /// behind the error page), or nil: a fresh tab, or a failure after commit.
    public var pageUnderFailedLoad: URL? {
        guard let error = loadError, let url = pool?.existingWebView(for: self)?.url, url != error.url else { return nil }
        return url
    }

    /// Leaves a failed load's error page for the page still under it, as Stop before commit does
    /// (docs/state-rules.md §7): its address and controls come back, nothing loads again. The
    /// content rules were set for the failed destination when it started, so they are set for
    /// the page shown again (an Open Anyway site keeps its pages list off, and the other way round).
    public func leaveFailedLoad() {
        guard let url = pageUnderFailedLoad else { return }
        pool?.reapplyContentRules(for: self, mainFrameURL: url)
        set(\.url, url)
        set(\.loadError, nil)
    }

    /// How many times the person stopped this tab's load: a picture held over the page keeps
    /// standing (eased) rather than give way to a page stopped before it painted.
    @ObservationIgnored public private(set) var stopCount = 0

    /// A load that never began, even when asked (fix-relaunch-white): the tab shows the error
    /// page a timed-out load shows, with Reload, never a white page.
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

    /// The page menu's "Request Desktop/Mobile Site". Remembered for the site and applied by
    /// reloading. Nil returns the site to the automatic choice.
    public func setContentModeOverride(_ mode: ContentMode?) {
        pool?.setContentModeOverride(mode, for: self)
    }

    /// Asks WebKit whether anything plays and updates `isPlayingMedia`. The flags follow the
    /// page's play and pause events; call this before an automatic rule (archive, close) acts, so
    /// players the page never put in its document count too.
    public func refreshMediaState() async {
        await pool?.slot(for: self)?.refreshMediaPlayback()
    }

    /// The default page appearance and each site's own, as this tab's kind of tab sees them (a
    /// private tab: the session's own choices over the regular ones).
    public var pageAppearanceChoices: PageAppearanceChoices {
        pool?.pageAppearanceChoices(isPrivate: isPrivate) ?? PageAppearanceChoices()
    }

    /// The site the per-site choices are remembered under (the host without `www.`), nil for a
    /// page that is not on a site.
    public var siteKey: String? { NavigationRules.siteKey(for: url) }

    /// Sets this site's own page appearance (nil: follow the default). Applied to the pages on
    /// screen at once without a reload; returns once they drew it, for the shell's crossfade.
    @discardableResult
    public func setPageAppearance(_ appearance: PageAppearance?, source: String = "menu") async -> Bool {
        await pool?.setPageAppearance(appearance, for: self, source: source) ?? false
    }

    /// The page menu's "Translate Page": into `translationTarget`, on the device. The system may
    /// first ask to download the languages. Later pages of this tab in the same language are
    /// translated too, until `showOriginal()`.
    public func translate() {
        pool?.translate(self)
    }

    /// The page menu's "Show Original": the page's own text back at once, without a reload.
    public func showOriginal() {
        pool?.showOriginal(self)
    }

    /// One step larger (`FixedChoices.pageZoomSteps`), remembered for the site.
    public func zoomIn() {
        if let zoom = PageZoom.zoomedIn(from: pageZoom) { pool?.setPageZoom(zoom, for: self) }
    }

    /// One step smaller, remembered for the site.
    public func zoomOut() {
        if let zoom = PageZoom.zoomedOut(from: pageZoom) { pool?.setPageZoom(zoom, for: self) }
    }

    /// Back to 100%; the site forgets its zoom.
    public func resetZoom() {
        pool?.setPageZoom(PageZoom.actualSize, for: self)
    }

    /// The page menu's "Find on Page": the system find bar (`UIFindInteraction`) over this tab's
    /// page. It sits above the keyboard; matches scroll into view clear of the insets the shell set
    /// with `WebViewPool.setInsets`. Does nothing for a tab without a page on screen.
    public func beginFind() {
        pool?.beginFind(in: self)
    }

    /// "Save PDF to Files": downloads the page's own file into the downloads folder through the
    /// normal download path, so the shell hears `downloadDidStart` and `downloadDidEnd` and can
    /// share or preview the finished file. Meant for PDF tabs (`isPDF`); works for any page URL.
    public func saveToDownloads() {
        guard let url else { return }
        Signposts.signposter.emitEvent(Signposts.savePage)
        pool?.startDownload(url, from: self)
    }

    /// The tab's state for session restore after the app quits. Live tabs read it from their web
    /// view; discarded tabs return what they hold.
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
