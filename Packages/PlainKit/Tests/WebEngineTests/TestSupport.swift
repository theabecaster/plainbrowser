#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import Storage
import WebKit
@testable import WebEngine

struct Timeout: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

/// How long a wait on WebKit may take before the test calls it stuck. Every wait here is on
/// WebKit's own processes (web content, networking), which a test can't hurry: at load averages
/// of 50 to 400 a page on 127.0.0.1 took more than 15 s before its request even reached the test
/// server ("served []" in the timeout; lane flaky-load, 2026-12-09). A wait returns as soon as its
/// condition holds, so the deadline costs nothing on a pass; it only bounds a real hang.
let webKitWait = Duration.seconds(60)

@MainActor
func waitUntil(
    _ what: @autoclosure () -> String, timeout: Duration = webKitWait, _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        // `what` is read at the timeout: an interpolated state says what it was then.
        if ContinuousClock.now > deadline { throw Timeout(what: what()) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// `waitUntil` for a check that asks the page (a script's answer): waits for what the page shows
/// instead of sleeping and then checking, which a loaded test Mac outruns.
@MainActor
func waitUntilAsync(
    _ what: @autoclosure () -> String, timeout: Duration = webKitWait, _ condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while try await !condition() {
        if ContinuousClock.now > deadline { throw Timeout(what: what()) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

func ms(_ duration: Duration) -> Double {
    let (seconds, attoseconds) = duration.components
    return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
}

func describe(_ samples: [Duration]) -> String {
    let values = samples.map(ms).sorted()
    guard !values.isEmpty else { return "n/a" }
    let median = values[values.count / 2]
    return String(format: "median %.2f ms, min %.2f, max %.2f (n=%d)", median, values[0], values.last!, values.count)
}

/// Prints a measured number in a form that is easy to grep from the test log.
func report(_ line: String) {
    print("[plain-measure] \(line)")
}

/// The shell, faked: records every call and answers with preset values.
@MainActor
final class FakeHost: EngineHost {
    weak var pool: WebViewPool?
    /// When set, opened child tabs are attached here at once, as the shell would.
    var childContainer: UIView?

    var opened: [(child: Tab, opener: Tab)] = []
    var closeRequests: [Tab] = []
    var keepsCrashing: [Tab] = []
    var alerts: [String] = []
    var confirmAnswer = true
    var promptAnswer: String? = "typed"
    var credential: URLCredential?
    var authRequests: [AuthenticationRequest] = []
    var certificateErrors: [CertificateError] = []
    var proceedPastCertificateError = false
    var externalURLs: [URL] = []
    var resubmitAnswer = false
    var resubmitAsks = 0
    var permissionAnswer = true
    var permissionAsks: [(permissions: [SitePermission], site: String)] = []
    /// Runs while the prompt is up, before the answer comes back (a clear racing the prompt).
    var whilePermissionAsks: (() async -> Void)?
    var startedDownloads: [Download] = []
    var endedDownloads: [Download] = []
    /// Wallet sheets asked for: the download and how many passes. `walletShows` false answers
    /// that the sheet can't be shown; the sheet "closes" at once (`done` runs) otherwise.
    var walletOffers: [(download: Download, count: Int)] = []
    var walletShows = true

    func pool(_ pool: WebViewPool, didOpen child: Tab, from opener: Tab) {
        opened.append((child, opener))
        if let childContainer { pool.attach(child, to: childContainer) }
    }

    func pool(_ pool: WebViewPool, tabRequestsClose tab: Tab) {
        closeRequests.append(tab)
    }

    func pool(_ pool: WebViewPool, tabKeepsCrashing tab: Tab) {
        keepsCrashing.append(tab)
    }

    func tab(_ tab: Tab, alert message: String, from site: String) async {
        alerts.append(message)
    }

    func tab(_ tab: Tab, confirm message: String, from site: String) async -> Bool {
        alerts.append(message)
        return confirmAnswer
    }

    func tab(_ tab: Tab, prompt message: String, defaultText: String?, from site: String) async -> String? {
        alerts.append(message)
        return promptAnswer
    }

    func tab(_ tab: Tab, credentialFor request: AuthenticationRequest) async -> URLCredential? {
        authRequests.append(request)
        return credential
    }

    func tab(_ tab: Tab, shouldProceedPast error: CertificateError) async -> Bool {
        certificateErrors.append(error)
        return proceedPastCertificateError
    }

    /// Each custom-scheme open the shell was asked for, and whether it was to ask first.
    var externalOpens: [(url: URL, asking: Bool)] = []
    var externalResult = ExternalOpenResult.opened
    func tab(_ tab: Tab, openExternally url: URL, asking: Bool) async -> ExternalOpenResult {
        externalURLs.append(url)
        externalOpens.append((url, asking))
        return externalResult
    }

    /// Redirect hops offered to apps, and the paths an app "takes".
    var appOffers: [URL] = []
    var appTakesPaths: Set<String> = []
    /// While true, an offer waits here for its answer (a check that has not answered yet).
    var holdsAppAnswers = false
    /// While true, an offer waits before iOS would be asked (a scene that is not active yet).
    var holdsBeforeAsking = false
    /// Offers that were no longer wanted when iOS could be asked.
    var unwantedOffers = 0
    func tab(_ tab: Tab, appTakes url: URL, isWanted: @escaping () -> Bool) async -> Bool {
        appOffers.append(url)
        while holdsBeforeAsking { try? await Task.sleep(for: .milliseconds(5)) }
        guard isWanted() else {
            unwantedOffers += 1
            return false
        }
        while holdsAppAnswers { try? await Task.sleep(for: .milliseconds(5)) }
        return appTakesPaths.contains(url.path())
    }

    var tabsTakenByApps: [Tab] = []
    func pool(_ pool: WebViewPool, appTookLinkIn tab: Tab) {
        tabsTakenByApps.append(tab)
    }

    var openFailures = 0
    func tabCouldNotOpenLink(_ tab: Tab) {
        openFailures += 1
    }

    var plainLinks: [URL] = []
    func tab(_ tab: Tab, openPlainLink url: URL) {
        plainLinks.append(url)
    }

    func tab(_ tab: Tab, leavesPostFrameTo url: URL) {
        tab.load(url)
    }

    func pool(_ pool: WebViewPool, shouldResubmitFormIn tab: Tab) async -> Bool {
        resubmitAsks += 1
        return resubmitAnswer
    }

    func tab(_ tab: Tab, allow permissions: [SitePermission], forSite site: String) async -> Bool {
        permissionAsks.append((permissions, site))
        await whilePermissionAsks?()
        return permissionAnswer
    }

    /// Sites the shell told that passkeys can't work yet.
    var passkeyNotices: [String] = []
    /// Whether the fake shell says it showed the notice (a page on screen).
    var showsPasskeyNotice = true
    func tab(_ tab: Tab, couldNotUsePasskeysOn site: String) -> Bool {
        guard showsPasskeyNotice else { return false }
        passkeyNotices.append(site)
        return true
    }

    /// Pop-up notices the shell was told of (the count held back each time), and whether the fake
    /// shell says it showed them.
    var popupNotices: [Int] = []
    var showsPopupNotice = true
    func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool {
        guard showsPopupNotice else { return false }
        popupNotices.append(count)
        return true
    }

    /// AutoFill: every offer the shell was told of (nil: put it away), and what sent forms held.
    var autoFillOffers: [AutoFillOffer?] = []
    var sentCaptures: [AutoFillCapture] = []
    func tab(_ tab: Tab, offersAutoFill offer: AutoFillOffer?) {
        autoFillOffers.append(offer)
    }

    func tab(_ tab: Tab, sent captures: [AutoFillCapture]) {
        sentCaptures += captures
    }

    /// Requests for features iOS has off for Plain, as the shell is told of them.
    var deniedRequests: [(features: [SystemFeature], site: String)] = []
    func tab(_ tab: Tab, wasDenied features: [SystemFeature], forSite site: String) {
        deniedRequests.append((features, site))
    }

    func downloadDidStart(_ download: Download) {
        startedDownloads.append(download)
    }

    func downloadDidEnd(_ download: Download) {
        endedDownloads.append(download)
    }

    func download(_ download: Download, addToWallet passes: WalletPasses, done: @escaping () -> Void) -> Bool {
        guard walletShows else { return false }
        walletOffers.append((download, passes.count))
        Task { @MainActor in done() }
        return true
    }

    /// Calendar files, cards and models shown in their system sheet, and whether that sheet shows
    /// (false: as if the window were going). The sheet closes at once unless `holdsSystemSheets`;
    /// then `closeSystemSheet()` closes it.
    var systemSheets: [(download: Download, content: SystemFileContent)] = []
    var systemSheetShows = true
    var holdsSystemSheets = false
    private var heldSystemSheet: (() -> Void)?

    func download(_ download: Download, show content: SystemFileContent, done: @escaping () -> Void) -> Bool {
        guard systemSheetShows else { return false }
        systemSheets.append((download, content))
        if holdsSystemSheets { heldSystemSheet = done } else { Task { @MainActor in done() } }
        return true
    }

    func closeSystemSheet() {
        heldSystemSheet?()
        heldSystemSheet = nil
    }

    var hasOtherPane = false
    var openedLinks: [(url: URL, placement: LinkOpenPlacement)] = []
    var sharedLinks: [URL] = []
    var completedLinkActions: [(action: LinkMenuItem, succeeded: Bool)] = []

    func canOpenInOtherPane(from tab: Tab) -> Bool {
        hasOtherPane
    }

    func tab(_ tab: Tab, open url: URL, placement: LinkOpenPlacement) {
        openedLinks.append((url, placement))
    }

    func tab(_ tab: Tab, share url: URL, from sourceView: UIView, sourceRect: CGRect) {
        sharedLinks.append(url)
    }

    func tab(_ tab: Tab, didComplete action: LinkMenuItem, succeeded: Bool) {
        completedLinkActions.append((action, succeeded))
    }
}

/// Records every `apply` per controller, like `ContentBlocker` would act on them.
@MainActor
final class RecordingRules: UserContentRules {
    var applied: [(controller: ObjectIdentifier, url: URL?, isPrivate: Bool)] = []
    var released: [ObjectIdentifier] = []

    func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
        applied.append((ObjectIdentifier(controller), mainFrameURL, isPrivate))
    }

    func release(_ controller: WKUserContentController) {
        released.append(ObjectIdentifier(controller))
    }
}

/// A window, a pool with a fake shell, and a local server.
@MainActor
final class Harness {
    let server: TestServer
    let pool: WebViewPool
    let host = FakeHost()
    let window: UIWindow
    /// The main pane: a phone-sized view in the window.
    let container: UIView
    let directory: URL

    init(
        paneSize: CGSize = CGSize(width: 390, height: 780),
        permissionStore: any SitePermissionStore = InMemorySitePermissionStore(),
        contentRules: (any UserContentRules)? = nil,
        tabStates: Bool = false,
        pageZooms: any SitePageZoomStore = InMemorySitePageZoomStore(),
        popups: any SitePopupStore = InMemorySitePopupStore(),
        passkeysEnabled: Bool = false,
        darkPages: any PageAppearanceStore = InMemoryPageAppearanceStore(),
        hiddenItems: any HiddenItemsStore = InMemoryHiddenItemsStore(),
        pageScripts: (any PageScripts)? = nil,
        translator: (any PageTranslator)? = nil,
        syntheticPresses: Bool = true,
        downloadStore: (any DownloadListStore)? = nil,
        directory: URL? = nil,
        // The iPad's rule by default, so the desktop/mobile switch (a resize of the pane) runs on
        // the iPhone simulator; the iPhone's own (mobile everywhere) is tested with false.
        widePanesGetDesktop: Bool = true,
        route: @escaping @Sendable (TestServer.Request) -> TestServer.Response = Pages.route
    ) async throws {
        server = try await TestServer(route: route)
        let directory = directory ?? FileManager.default.temporaryDirectory.appending(path: "plain-c-\(UUID().uuidString)")
        self.directory = directory
        pool = WebViewPool(
            dataStore: .nonPersistent(),
            tabStates: tabStates ? TabStateStore(directory: directory.appending(path: "TabStates")) : nil,
            permissionStore: permissionStore,
            contentRules: contentRules,
            pageScripts: pageScripts,
            thumbnailDirectory: directory.appending(path: "Thumbnails"),
            downloadDirectory: directory.appending(path: "Downloads"),
            downloads: DownloadCoordinator(
                directory: directory.appending(path: "Downloads"), stagingDirectory: directory.appending(path: "Partial"),
                store: downloadStore
            ),
            pageZooms: pageZooms,
            popups: popups,
            passkeysEnabled: passkeysEnabled,
            darkPages: darkPages,
            hiddenItems: hiddenItems,
            translator: translator,
            allowsSyntheticPresses: syntheticPresses,
            widePanesGetDesktop: widePanesGetDesktop
        )
        pool.host = host
        host.pool = pool
        // The image is in the menu once the page answers, however long a loaded simulator takes
        // (a WebKit wait, `webKitWait`); no test here checks the cap itself.
        pool.pressedElementTimeout = webKitWait
        // A menu is for its test's last press however long a loaded simulator takes between the
        // two (2026-12-10: imageInAnIframeAddsImageItems took 8.6 s instead of 3.3 s on a busy
        // test Mac and lost its press to the 2 s window). An hour, far past the WebKit waits a
        // press's report and its menu's answer may each take. `thePoolsWindowDecidesWhichPressesCount`
        // and `pressesAreRealByDefaultAndCountWhileRecent` check the window itself.
        pool.pressRecency = .seconds(3_600)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        window.isHidden = false
        container = UIView(frame: CGRect(origin: .zero, size: paneSize))
        window.addSubview(container)
    }

    func makePane(size: CGSize) -> UIView {
        let view = UIView(frame: CGRect(origin: .zero, size: size))
        window.addSubview(view)
        return view
    }

    func cleanUp() {
        server.stop()
        window.isHidden = true
        try? FileManager.default.removeItem(at: directory)
    }

    /// Loads `path` in `tab` and waits until the page has finished loading.
    func load(_ path: String, in tab: Tab) async throws {
        let url = server.url(path)
        tab.load(url)
        try await waitForLoad(of: url, in: tab)
    }

    func waitForLoad(of url: URL, in tab: Tab) async throws {
        let webView = try #require(pool.existingWebView(for: tab))
        do {
            try await waitUntil("load of \(url.path())") {
                webView.url == url && !webView.isLoading && tab.url == url && !tab.isLoading
            }
        } catch is Timeout {
            // What a stalled load was doing, for the failure message.
            throw Timeout(what: "load of \(url.path()) (web view at \(webView.url?.path() ?? "nil"), loading \(webView.isLoading), "
                + "progress \(webView.estimatedProgress); tab at \(tab.url?.path() ?? "nil"), loading \(tab.isLoading); "
                + "served \(server.requests.map(\.path)))")
        }
    }

    func evaluate(_ script: String, in tab: Tab) async throws -> Any? {
        let webView = try #require(pool.existingWebView(for: tab))
        return try await webView.evaluateJavaScript(script)
    }
}

/// The test site.
enum Pages {
    static let password = "user:pass"

    @Sendable static func route(_ request: TestServer.Request) -> TestServer.Response {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        switch path {
        case "/a": return .html(page(title: "A", body: "<a id=next href='/b'>B</a>"))
        case "/b": return .html(page(title: "B", body: "<p>B</p>"))
        case "/framed-b": return .html(page(title: "Framed B", body: "<iframe src='/b'></iframe>"))
        case "/tall":
            return .html(page(title: "Tall", body: "<div style='height:5000px;background:linear-gradient(red,blue)'>tall</div>"))
        case "/opener":
            return .html(page(title: "Opener", body: "<script>window.addEventListener('message', e => document.title = 'got ' + e.data)</script>"))
        case "/child":
            return .html(page(title: "Child", body: "<script>if (window.opener) window.opener.postMessage('hello', '*')</script>"))
        case "/child-2", "/child-3", "/child-4", "/child-5":
            return .html(page(title: "Child " + path.dropFirst(7), body: "<script>if (window.opener) window.opener.postMessage('hello', '*')</script>"))
        case "/popper":
            // A page that opens windows by itself, with no tap: `?n=` of them, the last one
            // /child (it greets its opener), and with `&link` one more first, by a script's click
            // on a `target=_blank` link.
            let query = request.path.split(separator: "?").dropFirst().first.map(String.init) ?? ""
            let count = query.split(separator: "&").compactMap { $0.hasPrefix("n=") ? Int($0.dropFirst(2)) : nil }.first ?? 1
            let opens = (1..<max(1, count)).map { "window.open('/child-\($0 + 1)');" }.joined() + "window.open('/child');"
            let link = query.contains("link")
                ? "<a id=far href='/child-5' target=_blank>far</a><script>document.getElementById('far').click()</script>" : ""
            return .html(page(title: "Popper", body: """
                <script>window.addEventListener('message', e => document.title = 'got ' + e.data)</script>\(link)
                <script>\(opens)</script>
                """))
        case "/popper-framed":
            // The same page's pop-up from a frame of another site: the same server by its other name.
            let port = request.headers["host"]?.split(separator: ":").last.map(String.init) ?? ""
            return .html(page(title: "Framed Popper", body: "<iframe src='http://localhost:\(port)/popper'></iframe>"))
        case "/file.bin":
            return .data(Data(repeating: 7, count: 4096), type: "application/octet-stream",
                         headers: ["Content-Disposition": "attachment; filename=\"report.bin\""])
        case "/big.bin":
            return .data(bigFile, type: "application/octet-stream",
                         headers: ["Content-Disposition": "attachment; filename=\"big.bin\""])
        case "/raw":
            return .data(Data(repeating: 1, count: 1024), type: "application/x-plain-unknown")
        case "/doc.pdf":
            return .data(minimalPDF, type: "application/pdf")
        case "/blob":
            return .html(page(title: "Blob", body: """
                <a id=save download="notes.txt">save</a>
                <script>
                  const url = URL.createObjectURL(new Blob(['hello blob'], { type: 'text/plain' }));
                  document.getElementById('save').href = url;
                </script>
                """))
        case "/links":
            return .html(page(title: "Links", body: """
                <a id=far href='https://example.org/x'>far</a>
                <a id=mail href='mailto:someone@example.com'>mail</a>
                """))
        case "/secret":
            let expected = "Basic " + Data(password.utf8).base64EncodedString()
            if request.headers["authorization"] == expected {
                return .html(page(title: "Welcome", body: "welcome"))
            }
            var response = TestServer.Response.html(page(title: "Denied", body: "denied"))
            response.status = 401
            response.reason = "Unauthorized"
            response.headers["WWW-Authenticate"] = "Basic realm=\"Plain Test\""
            return response
        case "/form":
            return .html(page(title: "Form", body: "<form id=f method=post action='/b'><input name=q value=1></form>"))
        case "/ua":
            return .html(page(title: "UA", body: "<p>ua</p>"))
        case "/long":
            // Paragraphs without ids (the anchor goes by path), a field, and a wide block: a page
            // that reads differently at desktop and phone widths.
            let paragraphs = (1...120).map {
                "<p>Para \($0). The quick brown fox jumps over the lazy dog, again and again, so the line wraps.</p>"
            }.joined()
            return .html(page(title: "Long", body: "<input id=field name=q><select id=pick><option>a<option>b</select>" + paragraphs))
        default:
            return .notFound
        }
    }

    static func page(title: String, body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(title)</title></head><body>\(body)</body></html>
        """
    }

    /// Large enough that a cancel lands before it finishes.
    static let bigFile = Data(repeating: 3, count: 256 * 1024 * 1024)

    /// A one-page PDF.
    static let minimalPDF: Data = {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
        return renderer.pdfData { context in
            context.beginPage()
            ("PDF page" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
        }
    }()
}
#endif
