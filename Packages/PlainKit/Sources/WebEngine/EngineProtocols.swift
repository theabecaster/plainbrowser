#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import Storage
import UIKit
import WebKit

// The seams the engine needs from the layers around it. Storage implements the stores; the shell
// implements the presenters. Every requirement is small so a test fake is a few lines.

// MARK: - Storage seams (the lead wires real implementations)

/// What a discarded or closed-app tab needs to come back with its history, scroll position and
/// sessionStorage. The pool writes it, encoded with `encoded()`, to Storage's `TabStateStore` when
/// it discards a tab; after a relaunch, decode the file with `init(encoded:)` and pass it to
/// `WebViewPool.makeTab(id:restoring:)`.
nonisolated public struct TabRestorationState: Sendable, Codable, Equatable {
    public var url: URL?
    public var title: String
    /// `WKWebView.interactionState`: back/forward list and scroll position, opaque to us.
    public var interactionState: Data?
    /// `WKWebView.fetchData(of: .sessionStorage)`, opaque to us.
    public var sessionStorage: Data?
    /// The current page is the result of a form submission (POST). Restoring it would send the
    /// form again, so the shell is asked first.
    public var isFormResult: Bool

    public init(
        url: URL?, title: String, interactionState: Data?, sessionStorage: Data?, isFormResult: Bool = false
    ) {
        self.url = url
        self.title = title
        self.interactionState = interactionState
        self.sessionStorage = sessionStorage
        self.isFormResult = isFormResult
    }

    private enum CodingKeys: String, CodingKey {
        case url, title, interactionState, sessionStorage, isFormResult
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        title = try container.decode(String.self, forKey: .title)
        interactionState = try container.decodeIfPresent(Data.self, forKey: .interactionState)
        sessionStorage = try container.decodeIfPresent(Data.self, forKey: .sessionStorage)
        isFormResult = try container.decodeIfPresent(Bool.self, forKey: .isFormResult) ?? false
    }

    /// A binary property list. Encode and decode off the main thread.
    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    public init(encoded data: Data) throws {
        self = try PropertyListDecoder().decode(TabRestorationState.self, from: data)
    }
}

/// Site permissions the web can ask for.
nonisolated public enum SitePermission: String, Sendable, Codable, CaseIterable {
    case camera, microphone, location, motion
}

extension SitePermission {
    /// The iOS switch a site's permission also needs; motion has none.
    nonisolated public var systemFeature: SystemFeature? {
        switch self {
        case .camera: .camera
        case .microphone: .microphone
        case .location: .location
        case .motion: nil
        }
    }
}

/// Remembers the answer to each permission prompt per site (an origin such as
/// `https://example.com`), so a site asks once. Per-site choices are remembered automatically,
/// never configured (AGENTS.md).
nonisolated public protocol SitePermissionStore: Sendable {
    /// The stored answer, or nil when the user was never asked.
    func isAllowed(_ permission: SitePermission, forSite site: String) async -> Bool?
    func setAllowed(_ allowed: Bool, _ permission: SitePermission, forSite site: String) async
    /// Every remembered answer for `site` (Site Settings' rows). Default: one read per permission.
    func answers(forSite site: String) async -> [SitePermission: Bool]
    /// A mark of Clear History and Data's deletes of the stored answers, read as a prompt
    /// goes up; nil when the store keeps none (default). Read at once, never awaited.
    func clearMark() -> Int?
    /// Remembers one answer for `permissions`, unless the stored answers were cleared since
    /// `mark` (checked where the store writes, so an answer given before a clear never lands
    /// after its delete). Default: `setAllowed` per permission, unchecked.
    func setAllowed(_ allowed: Bool, _ permissions: [SitePermission], forSite site: String, ifNotClearedSince mark: Int?) async
}

extension SitePermissionStore {
    nonisolated public func clearMark() -> Int? { nil }

    nonisolated public func setAllowed(
        _ allowed: Bool, _ permissions: [SitePermission], forSite site: String, ifNotClearedSince mark: Int?
    ) async {
        for permission in permissions { await setAllowed(allowed, permission, forSite: site) }
    }

    public func answers(forSite site: String) async -> [SitePermission: Bool] {
        var answers: [SitePermission: Bool] = [:]
        for permission in SitePermission.allCases {
            if let allowed = await isAllowed(permission, forSite: site) { answers[permission] = allowed }
        }
        return answers
    }
}

/// The desktop or mobile choice the page menu made for a site, remembered automatically.
///
/// Read on every main-frame navigation start, so `contentMode(forSite:)` must answer from memory:
/// load the stored map at launch and write changes behind it.
public protocol SiteContentModeStore: AnyObject {
    func contentMode(forSite site: String) -> ContentMode?
    func setContentMode(_ mode: ContentMode?, forSite site: String)
}

/// The page zoom the page menu set for a site, remembered automatically (docs/plan.md, 4b).
///
/// Read when each main-frame page commits, so `pageZoom(forSite:)` must answer from memory: load
/// the stored map at launch and write changes behind it. Nil means 100%.
public protocol SitePageZoomStore: AnyObject {
    func pageZoom(forSite site: String) -> Double?
    func setPageZoom(_ zoom: Double?, forSite site: String)
}

/// Rules applied to each web view's own `WKUserContentController`: content blocking.
/// `ContentBlocker` (ContentBlocking) has exactly these methods, so the shell conforms it with an
/// empty extension.
///
/// Every web view gets its own controller, so detaching rules for one site never touches another
/// tab. The pool calls `apply` once when it creates a web view and again at the start of every
/// main-frame navigation, before allowing it; it calls `release` when the web view goes away.
///
/// `isPrivate` says whether the web view is a private one (a private tab's, its popups', or a
/// link preview opened from one): its per-site choices are then the private session's. The pool
/// knows it at every call, so the rules never have to find out which tab a controller belongs to.
public protocol UserContentRules: AnyObject {
    func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool)
    func release(_ controller: WKUserContentController)
    /// The Privacy Report counts on a page only while this holds the token it had when the page
    /// committed: every bundled blocking list attached, unchanged since (`ContentBlocker`). Nil:
    /// nothing is counted.
    func countingToken(for controller: WKUserContentController) -> Int?
    /// Judges a page's failed loads; nil turns the Privacy Report's page script off.
    var trackerJudge: (any TrackerJudging)? { get }
}

extension UserContentRules {
    public func countingToken(for controller: WKUserContentController) -> Int? { nil }
    public var trackerJudge: (any TrackerJudging)? { nil }
}

/// User scripts the shell adds to every tab's own `WKUserContentController` (Reader's readerable
/// check). The pool calls `install` once, when it makes the controller, before the web view's
/// first navigation. It must be synchronous and cheap: read any script source ahead of time.
public protocol PageScripts: AnyObject {
    func install(in controller: WKUserContentController)
}

// MARK: - Shell seams

/// Child tabs, close requests and crashes. The shell owns the tab list (`TabStore`), so it decides
/// where a child tab goes.
public protocol TabPresenter: AnyObject {
    /// A page opened a popup, `window.open` or a `target=_blank` link. The shell must keep `child`
    /// (it is the only owner) and normally shows it at once; sign-in popups talk to `opener` through
    /// `window.opener`.
    func pool(_ pool: WebViewPool, didOpen child: Tab, from opener: Tab)
    /// `pool(_:didOpen:from:)` carrying the side-pane ticket captured at the popup request (B1).
    /// Default forwards to `pool(_:didOpen:from:)`.
    func pool(_ pool: WebViewPool, didOpen child: Tab, from opener: Tab, ticket: IntentGate.Ticket?)
    /// A script called `window.close()` on a tab it opened. The shell closes it and shows the opener.
    func pool(_ pool: WebViewPool, tabRequestsClose tab: Tab)
    /// The visible tab's page crashed again right after automatic reloads. The shell shows a
    /// "This page crashed" state with a reload button (`tab.reload()`).
    func pool(_ pool: WebViewPool, tabKeepsCrashing tab: Tab)
    /// A restored tab's page was the result of a form. True sends the form again; false restores
    /// history without loading, and `tab.isAwaitingResubmit` stays true until `tab.reload()`.
    func pool(_ pool: WebViewPool, shouldResubmitFormIn tab: Tab) async -> Bool
}

extension TabPresenter {
    public func pool(_ pool: WebViewPool, didOpen child: Tab, from opener: Tab, ticket: IntentGate.Ticket?) {
        self.pool(pool, didOpen: child, from: opener)
    }
}

/// `alert`, `confirm` and `prompt`. Only the visible tab's dialogs reach the shell; background tabs
/// get the dismissed answer, and a tab that shows too many in a row is silenced.
public protocol JavaScriptDialogPresenter: AnyObject {
    func tab(_ tab: Tab, alert message: String, from site: String) async
    func tab(_ tab: Tab, confirm message: String, from site: String) async -> Bool
    func tab(_ tab: Tab, prompt message: String, defaultText: String?, from site: String) async -> String?
}

/// An HTTP authentication request (Basic, Digest, NTLM).
public struct AuthenticationRequest: Sendable {
    public let host: String
    public let port: Int
    public let realm: String?
    /// True when the server will receive the password unencrypted (Basic over http).
    public let isPasswordSentInClear: Bool
    /// How many answers the server already rejected; show "wrong password" when above 0.
    public let previousFailureCount: Int
    public let proposedUser: String?
}

/// A main-frame load that failed because the server's certificate is not trusted.
public struct CertificateError: @unchecked Sendable {
    public let url: URL
    public let host: String
    /// The `NSURLError` code: untrusted, expired, not yet valid, unknown root or bad host.
    public let code: URLError.Code
    /// The server's trust, for showing certificate details.
    public let trust: SecTrust?
}

/// HTTP authentication and the certificate-error interstitial.
public protocol AuthenticationPresenter: AnyObject {
    /// Ask for a user name and password. Nil cancels, and the server's 401 page shows.
    func tab(_ tab: Tab, credentialFor request: AuthenticationRequest) async -> URLCredential?
    /// Show the certificate-error interstitial. True means the user chose to visit anyway: the
    /// pool trusts that certificate for this host until the app quits, then reloads.
    func tab(_ tab: Tab, shouldProceedPast error: CertificateError) async -> Bool
}

/// How a custom-scheme open ended.
public enum ExternalOpenResult: Sendable, Equatable {
    case opened
    /// The user answered Cancel.
    case declined
    /// iOS opened nothing: no app has the scheme.
    case failed
}

/// Links that leave the browser (docs/research/app-links.md). A tapped universal link needs
/// nothing here: allowing the navigation lets WebKit hand it to the app that claims it.
public protocol ExternalAppPresenter: AnyObject {
    /// A page wants to open a custom-scheme URL (`mailto:`, `tel:`, another app's scheme). With
    /// `asking`, the shell confirms with the user first ("Open this link in another app?");
    /// without, it opens it at once (mail, Messages, phone, FaceTime from a real tap).
    func tab(_ tab: Tab, openExternally url: URL, asking: Bool) async -> ExternalOpenResult
    /// A redirect hop of a load Plain started from outside: asks iOS to open `url` in the app
    /// that claims it (universal links only). True when an app took it; false shows nothing.
    /// `isWanted` is asked just before iOS is: false (the load was stopped or replaced while
    /// the check waited) opens nothing and answers false.
    func tab(_ tab: Tab, appTakes url: URL, isWanted: @escaping () -> Bool) async -> Bool
    /// An app took a redirect hop of the link `tab` was made for, before anything committed:
    /// the shell closes the tab (no Reopen offer: it never showed a page).
    func pool(_ pool: WebViewPool, appTookLinkIn tab: Tab)
    /// A custom-scheme open failed. Called at most once per tab per page; the shell says so.
    func tabCouldNotOpenLink(_ tab: Tab)
    /// A tapped `plainbrowser:` link in a page: the shell does what it says.
    func tab(_ tab: Tab, openPlainLink url: URL)
    /// The user tapped a web link in a post frame's embed (the author, another post): the app
    /// that claims it gets it first, as a tapped link in a page does; otherwise it loads in
    /// `tab` (`LinkSource.frameExit`, docs/research/app-links.md).
    func tab(_ tab: Tab, leavesPostFrameTo url: URL)
}

/// Camera, microphone, location and motion prompts. Answers are remembered per site through
/// `SitePermissionStore`, so this is called once per site and permission.
public protocol PermissionPresenter: AnyObject {
    func tab(_ tab: Tab, allow permissions: [SitePermission], forSite site: String) async -> Bool
}

/// Features iOS has switched off for Plain (docs/research/permissions-states.md). Every
/// requirement has a default, so a host without it keeps compiling.
public protocol SystemAccessPresenter: AnyObject {
    /// A page asked for `features` (camera, microphone, location) while iOS has them off for Plain,
    /// so WebKit denied it without asking; or Save Image found Photos off (`[.photos]`). Default:
    /// nothing.
    func tab(_ tab: Tab, wasDenied features: [SystemFeature], forSite site: String)
    /// What iOS allows for `features` changed (`WebViewPool.systemAccess`). Default: nothing.
    func pool(_ pool: WebViewPool, systemAccessDidChange features: Set<SystemFeature>)
    /// The device is online again after it was offline (`SystemAccessMonitor.onReconnect`).
    /// Default: nothing.
    func poolDidReconnect(_ pool: WebViewPool)
}

extension SystemAccessPresenter {
    public func tab(_ tab: Tab, wasDenied features: [SystemFeature], forSite site: String) {}
    public func pool(_ pool: WebViewPool, systemAccessDidChange features: Set<SystemFeature>) {}
    public func poolDidReconnect(_ pool: WebViewPool) {}
}

/// Where the Downloads list is kept across launches (the shell's database). Finished downloads
/// from regular tabs only; `DownloadCoordinator` never hands it a private one.
nonisolated public protocol DownloadListStore: Sendable {
    /// Oldest first. Throws when the list could not be read (it is then not empty: it is unread).
    func entries() async throws -> [DownloadEntry]
    func save(_ entry: DownloadEntry) async
    func remove(_ ids: [UUID]) async
    func removeAll() async
}

/// Download progress for the shell's downloads list.
public protocol DownloadPresenter: AnyObject {
    func downloadDidStart(_ download: Download)
    /// `download.state` is `.finished`, `.failed`, `.cancelled`, `.inWallet` or `.handedOff`.
    func downloadDidEnd(_ download: Download)
    /// A download was a Wallet pass that PassKit read: show the system's Add to Wallet sheet over
    /// whatever is on screen. False when it can't be shown (the window is going away); the pass is
    /// then saved as a download. `done` runs once the sheet is gone.
    func download(_ download: Download, addToWallet passes: WalletPasses, done: @escaping () -> Void) -> Bool
    /// A download was a calendar event, a contact card or a 3D model: show its system sheet (Add to
    /// Calendar, New Contact, AR Quick Look) over whatever is on screen. False when it can't be
    /// shown; the file is then saved as a download. `done` runs once the sheet is gone. Default:
    /// false.
    func download(_ download: Download, show content: SystemFileContent, done: @escaping () -> Void) -> Bool
}

extension DownloadPresenter {
    public func download(_ download: Download, show content: SystemFileContent, done: @escaping () -> Void) -> Bool { false }
}

/// Where a link from the link context menu opens.
public enum LinkOpenPlacement: Sendable, Equatable {
    /// A new tab, shown at once.
    case newTab
    /// A new private tab, shown at once, from a regular page: it has no opener (closing it never
    /// goes back into the regular page), and the window turns private.
    case privateTab
    /// A new tab behind the current one; the current tab stays on screen.
    case backgroundTab
    /// The other pane of a split (iPhone Duo). Offered only when `canOpenInOtherPane` is true.
    case otherPane
    /// A new window (a new scene) of its own. Offered only when `canOpenInNewWindow` is true.
    case newWindow
}

/// The link context menu's actions that need the shell: new tabs and panes, and the share sheet.
/// Copy Link, Download Linked File, Save Image and Copy Image run in the engine, which reports
/// them through `tab(_:didComplete:succeeded:)`.
///
/// Every requirement has a default, so a shell that predates the menu keeps compiling.
public protocol LinkMenuPresenter: AnyObject {
    /// Whether "Open in Other Pane" applies to links in `tab`: a second pane is on screen.
    /// Default: false.
    func canOpenInOtherPane(from tab: Tab) -> Bool
    /// Whether "Open in New Window" applies to links in `tab`: the system takes another window
    /// here. Default: false.
    func canOpenInNewWindow(from tab: Tab) -> Bool
    /// Open in New Tab, Open in Background, Open in Other Pane. Default: loads `url` in `tab`.
    func tab(_ tab: Tab, open url: URL, placement: LinkOpenPlacement)
    /// Share for a link. Default: the system share sheet from the view controller that holds
    /// `sourceView`, anchored at `sourceRect`.
    func tab(_ tab: Tab, share url: URL, from sourceView: UIView, sourceRect: CGRect)
    /// An action the engine ran has finished: for a confirmation (haptic or toast) or an error
    /// message. Default: nothing.
    func tab(_ tab: Tab, didComplete action: LinkMenuItem, succeeded: Bool)
    /// The link menu showed (`true`) or went away (`false`), so things that start on their own
    /// wait for it. Default: nothing.
    func tab(_ tab: Tab, linkMenuShown shown: Bool)
}

extension LinkMenuPresenter {
    public func canOpenInOtherPane(from tab: Tab) -> Bool { false }

    public func canOpenInNewWindow(from tab: Tab) -> Bool { false }

    public func tab(_ tab: Tab, open url: URL, placement: LinkOpenPlacement) {
        tab.load(url)
    }

    public func tab(_ tab: Tab, share url: URL, from sourceView: UIView, sourceRect: CGRect) {
        Signposts.signposter.emitEvent(Signposts.share)
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = sourceView
        sheet.popoverPresentationController?.sourceRect = sourceRect
        var responder: UIResponder? = sourceView
        while let next = responder, !(next is UIViewController) { responder = next.next }
        guard var presenter = responder as? UIViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        presenter.present(sheet, animated: true)
    }

    public func tab(_ tab: Tab, didComplete action: LinkMenuItem, succeeded: Bool) {}

    public func tab(_ tab: Tab, linkMenuShown shown: Bool) {}
}

/// Everything the shell implements for the engine. `LinkMenuPresenter`, `SignInPresenter`,
/// `SystemAccessPresenter`, `AutoFillPresenter` and `PopupPresenter` have defaults for every
/// requirement.
public typealias EngineHost = TabPresenter & JavaScriptDialogPresenter & AuthenticationPresenter
    & ExternalAppPresenter & PermissionPresenter & DownloadPresenter & LinkMenuPresenter
    & SignInPresenter & SystemAccessPresenter & AutoFillPresenter & PopupPresenter
#endif
