import CoreGraphics
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Values the web engine decides for the user, each with its reason (AGENTS.md, "Opinionated and
/// simple"). Shared tab values (`extraLiveTabs`, `thumbnailWidth`) are in BrowserCore's
/// `FixedChoices`; these are the engine-only ones, and can move there.
nonisolated public enum EngineChoices {
    // MARK: Tab tiers (docs/plan.md, "Engine rules" 2)

    /// Tabs that keep a web view, visible ones included. Hidden ones are suspended by WebKit and
    /// cost about 3-5 MB each, nearly all of it in WebKit's processes (the app's own side of ten
    /// is ~2 MB, docs/research/perf-pass-3.md); switching back to one is instant. Older tabs are discarded
    /// to `interactionState`. Busy tabs (media, capture, downloads) are kept beyond this.
    public static let maxWebViews = 8

    /// After a tab takes the warm web view, the next one is made this long after the take, in the
    /// run loop's default mode (not inside a scroll or a tracked gesture; an animation may still
    /// run, as for the gallery's spare), so the next New Tab or link opened in a new tab finds one
    /// ready instead of making a web view inside its tap (`WKWebView.init` and its attach were ~6 ms
    /// of the tap before the keyboard on the simulator, docs/research/perf-pass-3.md). One second
    /// clears a New Tab's keyboard rise (0.5 s).
    public static let rewarmDelay: Duration = .seconds(1)
    /// A rewarm that comes while the keyboard is rising or falling tries again this much later:
    /// longer than a frame, well under the keyboard's 0.5 s motion, so it lands soon after it ends.
    public static let rewarmRetry: Duration = .milliseconds(150)
    /// At most this many retries (3 s): a keyboard whose `did` notification never comes doesn't
    /// keep the rewarm waiting for ever.
    public static let rewarmRetries = 20

    // MARK: The ground under a tab's first page (`PageGround`)

    /// A page draws within a frame or two of the end of its load (up to 70 ms on the simulator).
    /// This is the end of the ground should WebKit's drawing never tell, far past any of them.
    public static let pageGroundLoadEndWait: Duration = .seconds(1)
    /// A page tells of its first paint up to 20 ms before WebKit applies the drawing (simulator);
    /// two frames at 60 Hz more than that, for a drawing that was already in.
    public static let pageGroundPaintWait: Duration = .milliseconds(50)
    /// A page that is asked whether it has painted, and draws nothing that counts as content (a
    /// spinner of bare boxes), shows after this much even if it never ends loading.
    public static let pageGroundPaintLimitMs = 5000
    /// An ask that fails (the page's process is not up yet, or another document took its place) is
    /// made again after this much. A window a script opened shows whatever it has after this many
    /// failed asks. An ask that waits has not failed: a page too busy to answer can't draw either.
    static let pageGroundWriteAskWait: Duration = .milliseconds(100)
    static let pageGroundWriteAsks = 20

    // MARK: The post frame

    /// The bar's progress while a post frame's embed loads: WebKit tells no progress for a frame
    /// inside Plain's host page, so the bar shows the start a page's load shows and fills when
    /// the embed is in.
    public static let postFrameStartProgress = 0.1
    /// Post View's picture fades off the website it gave way to in the app's crossfade
    /// (`Motion.crossfadeDuration`, 0.2 s; ui-motion §4.2: a change of content in place).
    public static let postViewRevealFade: TimeInterval = 0.2

    // MARK: Session cookies

    /// The folder in Application Support where each website data store's session cookies are
    /// kept between launches (`SessionCookieVault`), in Application Support/Plain.
    public static let sessionCookiesFolderName = "SessionCookies"

    /// The longest a page load waits for a store's saved session cookies to be put back (at
    /// launch, on a return from the background), and the longest the keeper waits for one reply
    /// of WebKit's network process. The check takes a few ms; a network process that is still
    /// starting on a loaded phone can take far longer, and past this the page loads without them
    /// rather than stay blank.
    public static let sessionCookiesWait: Duration = .seconds(2)

    /// A store's cookies are saved this long after they last changed, as well as when the app
    /// leaves: a sign-out (a cookie deleted) reaches the file before WebKit's process can end,
    /// while a page that sets cookies all the time costs one save per 5 s at most (a read of the
    /// jar from the network process, the write off the main thread).
    public static let cookieSaveDelay: Duration = .seconds(5)

    // MARK: Saving tabs

    /// A tab is saved this long after its last main-frame load or detach, so a burst of loads
    /// writes one file.
    public static let saveDebounce: Duration = .seconds(1)
    /// The longest the engine waits for a WebContent process to answer (`fetchData`,
    /// `restoreData`, `takeSnapshot`). A frozen process may never answer; past this the engine
    /// goes on without sessionStorage or the thumbnail.
    public static let webKitReplyTimeout: Duration = .milliseconds(400)
    /// After Don't Send on a restored form result, its page's process is started before its
    /// history comes back, and the user's commands wait for the page's load to be held, each at
    /// most this long (a process starts in 0.1 to 0.5 s, simulator, 2026-12-10). Past it the
    /// restore goes on, and the commands run without sending a form until a page commits or the
    /// process ends.
    public static let heldPageSettleTimeout: Duration = .seconds(5)

    /// The link menu waits this long for the page to say which image was pressed. The menu opens
    /// after the long-press delay anyway; past this it opens without the image items rather than
    /// hold the finger on a busy page.
    public static let pressedElementTimeout: Duration = .milliseconds(120)

    // MARK: Thumbnails (docs/plan.md, "Engine rules" 3)

    /// Thumbnails are stored at this many pixels per point of `FixedChoices.thumbnailWidth`: a
    /// 3x screen's pixels on a card (about 780 px wide, 3.8 times the pixels of the old 400 px
    /// capture, about 44% of a 3x full-screen snapshot). At 2x a card upscaled them and read
    /// blurry.
    public static let thumbnailPixelsPerPoint: CGFloat = 3
    /// JPEG quality on disk: invisible loss at card size, a third of PNG's size and write time.
    public static let thumbnailJPEGQuality: CGFloat = 0.7
    /// A snapshot whose 32 × 32 reduction has no channel more than this far (0–255) from its first
    /// pixel is one flat color: the bare background of a page WebKit had not drawn yet when it
    /// left the screen. It is dropped and the card draws the tab's site (a blank slab read as a
    /// broken card, F10). Above JPEG and resampling noise, far below any page's text.
    public static let blankThumbnailTolerance = 6
    /// The bar swipe's full-screen preview of a neighbour tab, in pixels per point (docs/plan.md,
    /// motion table): sharp enough full width, and a third fewer pixels than a 3x screen. Only the
    /// two neighbours of the tab on screen keep one.
    public static let swipeSnapshotPixelsPerPoint: CGFloat = 2
    /// Decoded thumbnails kept in memory. About 8 cards (5 MB each at card size); the rest
    /// reload from disk on demand. Dropped on a memory warning.
    public static let thumbnailMemoryBytes = 40 * 1024 * 1024

    // MARK: Desktop or mobile site (docs/plan.md, section 4b)

    /// Off the iPhone, a pane whose shorter side is at least this wide gets desktop sites: a full
    /// iPad window does, a narrow iPad split does not.
    public static let desktopMinimumSide: CGFloat = 600

    /// Whether a wide pane (`desktopMinimumSide`) gets desktop sites without a site's own choice:
    /// as Safari, never on an iPhone, the Duo's inner screen included (owner, 2026-12-01: "just
    /// match safari"). Safari on the Duo asks for the mobile site on both screens (measured,
    /// docs/research/media-playback.md), and a desktop site's player there has no fullscreen
    /// (no Fullscreen API on iPhone) and says "your browser doesn't support full screen", where
    /// the mobile site's player opens the native one. Desktop Site, chosen per site, still wins.
    /// By idiom, like `allowsElementFullscreen(on:)`.
    #if canImport(UIKit)
    public static func widePanesGetDesktopSites(on idiom: UIUserInterfaceIdiom) -> Bool {
        idiom != .phone
    }
    #endif

    // MARK: Media (docs/research/media-playback.md)

    /// Whether pages may take element fullscreen (the Fullscreen API, `requestFullscreen` on any
    /// element): as Safari allows it, on iPad and Mac but never on iPhone. Without it a site's
    /// player (YouTube, Vimeo, X) falls back to the video's own fullscreen, which on iOS is the
    /// system's native player with its gestures, picture in picture, AirPlay and rotation. With
    /// it, those sites fullscreen their own web player box instead: the odd fullscreen the owner
    /// saw. Decided by the system's idiom, not the window's size: Safari on the Duo is iPhone
    /// Safari on both screens (measured, docs/research/media-playback.md), and a web page must not
    /// see the API appear or vanish with a fold.
    #if canImport(UIKit)
    public static func allowsElementFullscreen(on idiom: UIUserInterfaceIdiom) -> Bool {
        idiom != .phone
    }
    #endif

    // MARK: Abuse limits (idea from firefox-ios `PopupThrottler`, MPL-2.0; no code taken)

    /// Popups one tab may open within `popupWindow`. Sign-in flows open one; spam opens many.
    public static let popupLimit = 2
    public static let popupWindow: Duration = .seconds(2)
    /// JavaScript dialogs one tab may show within `dialogWindow`; then they are dismissed unseen,
    /// which ends `alert()` loops.
    public static let dialogLimit = 5
    public static let dialogWindow: Duration = .seconds(20)
    /// External-app prompts (custom schemes) one tab may raise within `externalAppWindow`.
    public static let externalAppLimit = 2
    public static let externalAppWindow: Duration = .seconds(10)

    // MARK: Links that belong to an app (docs/research/app-links.md, section 6)

    /// How long a link from another app waits for iOS to say whether an app takes it before its
    /// tab shows, unloaded. A failure fallback only: in the simulator a "no app" answer took
    /// 161 ms at worst and an "app opened" answer 385 ms, and a link must never be lost when the
    /// system never answers.
    public static let appLinkArrivalWait: Duration = .seconds(3)
    /// Redirect hops of one outside load that Plain offers to an app. Trackers use one to three
    /// hops; more is a loop or an ad bounce.
    public static let appLinkRedirectChecks = 5
    /// How long a host Plain handed to an app stays in Plain when the link comes back from
    /// another app (no ping-pong). Long enough for "open in browser" in the app; short enough
    /// that a later link tries the app again.
    public static let appLinkReturnWindow: Duration = .seconds(60)
    /// How recent a real tap (a touch that did not move, Return or Space) must be for a link
    /// activation to count as tapped. WebKit reports a script's `click()` as a link activation
    /// too; a navigation a second after the touch is the page's, not the user's.
    public static let tapWindow: Duration = .seconds(1)
    /// Finger travel that still counts as a tap, in points: UIKit's own tap allowance. Further
    /// is a scroll or a drag, which never opens a link.
    public static let tapSlop: CGFloat = 10
    /// Schemes a real tap opens at once, with no question: mail, Messages, phone and FaceTime.
    /// The tap is the intent, a composer can be cancelled, and iOS confirms a call itself (Chrome
    /// and Firefox do the same).
    public static let directSchemes: Set<String> = ["mailto", "sms", "tel", "telprompt", "facetime", "facetime-audio"]
    /// Schemes that always ask, tapped or not: they run automations (Chrome's rule).
    public static let alwaysAskSchemes: Set<String> = ["shortcuts", "workflow"]
    /// The load bar's fill while a tab waits for a late app check with nothing loading: WebKit's
    /// own first step, so the bar reads as "started", as it does when a load begins.
    public static let heldLoadProgress = 0.1
    /// Plain's own domain: its links are handled inside Plain, never offered to an app.
    public static let plainHost = "plainbrowser.com"

    // MARK: Crash recovery (docs/plan.md, "Engine rules" 6)

    /// Automatic reloads after a web content crash within `crashWindow`. One more crash shows the
    /// shell's "page crashed" state instead of looping.
    public static let crashReloadLimit = 2
    public static let crashWindow: Duration = .seconds(30)
    /// WebKit ends a stopped load well inside this. Still loading after it, the load has no process
    /// left to end it, and Plain ends it another way (`WebViewPool.stopAsked`).
    static let stopSettle: Duration = .seconds(1)

    // MARK: Identity

    /// Appended to WebKit's user agent so sites see Safari. Google sign-in rejects embedded browser
    /// user agents (docs/research/notes.md). Safari's version follows the OS version.
    public static var applicationNameForUserAgent: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(version.majorVersion).\(version.minorVersion) Mobile/15E148 Safari/604.1"
    }

    /// The user agent of an embed document's read (`EmbedDocumentFetch`): Safari on an iPhone,
    /// what the embed's own web view sends, so the platform answers with the same document.
    public static var embedDocumentUserAgent: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(version.majorVersion)_\(version.minorVersion) like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) " + applicationNameForUserAgent
    }
    /// An embed document's read gives up after this in all (a deadline, not an idle timeout):
    /// the embed's own signs decide then. Well inside `postFrameLoadWait`, so a slow read never
    /// turns a shown post into a fallback.
    static let embedDocumentTimeout: TimeInterval = 6
    /// The documents read are 40 to 65 KB (Facebook's video embed, Threads' post, 2026-12-08).
    /// A far larger one is not the page the rules know.
    static let embedDocumentMaxBytes = 2_000_000

    /// The whole user agent in desktop mode: Safari on a Mac. WebKit's desktop mode would append
    /// `applicationNameForUserAgent`, and its `Mobile` token makes some sites serve mobile pages.
    public static var desktopUserAgent: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/\(version.majorVersion).\(version.minorVersion) Safari/605.1.15"
    }

    /// The folder in Documents that downloads go to, visible in the Files app.
    public static let downloadsFolderName = "Downloads"
    /// The folder in Caches where running downloads are written, outside Files.
    public static let partialDownloadsFolderName = "PartialDownloads"
}
