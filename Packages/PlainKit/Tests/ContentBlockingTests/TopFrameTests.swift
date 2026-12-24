// The page the user opened is never blocked by a rule that doesn't say `$document`, as in
// Adblock: the lists' top-frame rule (tools/blocklists, "The page the user opened";
// docs/decisions.md, "Content blocking lists", 2026-12-05). WebKit runs these; macOS WebKit applies
// the same rules, so they run in `swift test` too (about 2 s), not only on a simulator.
import BrowserCore
@testable import ContentBlocking
import CryptoKit
import Foundation
import Testing
import WebKit

@MainActor
@Suite(.serialized) struct TopFrameTests {
    /// The owner's report: an Instagram ad link to a shop's `/adv/` page showed "This site is
    /// restricted on this device." (EasyList's `.com/adv/`, no type, blocked the page itself).
    static let reportedPage = URL(string:
        "\(TopFrameProbe.scheme)://www.olive-verse.com/adv/christmas2?fbclid=IwZXh0bgNhZW0BMABhZGlkAasdfghjkl&utm_source=ig&utm_medium=paid&utm_id=120200000000000000&utm_content=christmas")!

    /// The bundled list that holds EasyList's `.com/adv/` rule opens both pages under `/adv/`, and
    /// still blocks an image and an iframe under `/adv/` on them.
    @Test func bundledListOpensTheReportedPageAndStillBlocksItsAds() async throws {
        let directory = try #require(RuleListManifest.bundledDirectory)
        let manifest = try await RuleListManifest.load(from: directory)
        let filter = #""url-filter":"\\.com\\/adv\\/""#
        let list = try #require(try manifest.lists.first {
            try String(contentsOf: directory.appendingPathComponent($0.file), encoding: .utf8).contains(filter)
        })
        let json = try String(contentsOf: directory.appendingPathComponent(list.file), encoding: .utf8)
        let probe = try await TopFrameProbe(json: json)
        defer { probe.cleanUp() }

        for page in [Self.reportedPage, URL(string: "\(TopFrameProbe.scheme)://www.example.com/adv/x")!] {
            let result = try await probe.load(page)
            #expect(result.requested.contains(page), "\(page)")
            #expect(!result.adImageLoaded, "\(page)")
            #expect(!result.requested.contains(TopFrameProbe.adImage), "\(page)")
            #expect(!result.requested.contains(TopFrameProbe.adFrame), "\(page)")
        }
    }

    /// A small list in the order the tool writes: a `document`-only rule still blocks the page the
    /// user opened (WebKit's error 104, Plain's "Plain blocked this page."), and a hiding rule
    /// after the top-frame rule still hides.
    @Test func documentRulesStillBlockAndHidingStillHides() async throws {
        let probe = try await TopFrameProbe(json: "[" + [
            Self.adv, Self.topFrame, Self.hide, Self.blockedPageRule,
        ].joined(separator: ",") + "]")
        defer { probe.cleanUp() }

        let opened = try await probe.load(URL(string: "\(TopFrameProbe.scheme)://www.example.com/adv/x")!)
        #expect(!opened.adImageLoaded)
        #expect(!opened.requested.contains(TopFrameProbe.adFrame))
        #expect(opened.hidden)

        let error = await #expect(throws: (any Error).self) {
            try await probe.load(URL(string: "\(TopFrameProbe.scheme)://www.example.com/blocked-page")!)
        }
        let nsError = try #require(error as NSError?)
        #expect(LoadFailure(domain: nsError.domain, code: nsError.code) == .blockedByPlain, "\(nsError)")
    }

    /// Hiding rules above the top-frame rule keep hiding: WebKit doesn't undo a page's hiding with
    /// an ignore-previous-rules for its document, a site's own rules or generic ones (measured;
    /// the tool keeps the converter's hiding where it put it).
    @Test func hidingAboveTheTopFrameRuleStays() async throws {
        let page = URL(string: "\(TopFrameProbe.scheme)://www.example.com/page")!
        for hide in [Self.siteHide, Self.hide] {
            let probe = try await TopFrameProbe(json: "[" + [hide, Self.adv, Self.topFrame].joined(separator: ",") + "]")
            defer { probe.cleanUp() }
            #expect(try await probe.load(page).hidden, "\(hide)")
        }
    }

    /// Open Anyway (owner, 2026-12-05): a page the pages list blocked opens once the user chooses
    /// it, on that site only, and its ads stay blocked. Through `ContentBlocker`, with a network
    /// list and a pages list as the tool writes them.
    @Test func openAnywayOpensTheSiteAndKeepsItsAdsBlocked() async throws {
        let (store, storeURL) = try makeTemporaryStore()
        defer { removeStore(at: storeURL) }
        let directory = try Self.writeLists([
            ("blocklist-01", "[" + [Self.adv, Self.topFrame].joined(separator: ",") + "]", nil),
            ("blocklist-pages", "[" + Self.blockedPageRule + "]", "pages"),
        ])
        defer { removeStore(at: directory) }
        let saved = MemoryAllowListStore()
        let blocker = ContentBlocker(allowListStore: saved, store: store, resourceDirectory: directory)
        let report = await blocker.prepare()
        #expect(report.failures.isEmpty, "\(report.failures)")

        let controller = WKUserContentController()
        let probe = TopFrameProbe(controller: controller)
        let blocked = URL(string: "\(TopFrameProbe.scheme)://www.example.com/blocked-page")!
        let otherSite = URL(string: "\(TopFrameProbe.scheme)://www.example.org/blocked-page")!

        blocker.apply(to: controller, forMainFrameURL: blocked)
        let error = await #expect(throws: (any Error).self) { try await probe.load(blocked) }
        #expect((error as NSError?)?.code == 104)

        blocker.openPageAnyway(host: "www.example.com")
        #expect(blocker.isPageOpenedAnyway(URL(string: "https://m.example.com/x")))
        blocker.apply(to: controller, forMainFrameURL: blocked)
        let opened = try await probe.load(blocked)
        #expect(!opened.adImageLoaded)
        #expect(!opened.requested.contains(TopFrameProbe.adImage))
        #expect(!opened.requested.contains(TopFrameProbe.adFrame))

        // Saved: the next launch keeps it.
        await blocker.waitForPendingSaves()
        #expect(await saved.openedPages == ["example.com"])
        let relaunched = ContentBlocker(allowListStore: saved, store: store, resourceDirectory: directory)
        await relaunched.prepare()
        #expect(relaunched.isPageOpenedAnyway(blocked))

        // A private tab's choice is the private session's only.
        blocker.openPageAnyway(host: "example.org", isPrivate: true)
        #expect(blocker.isPageOpenedAnyway(otherSite, isPrivate: true))
        #expect(!blocker.isPageOpenedAnyway(otherSite))
        blocker.endPrivateSession()
        #expect(!blocker.isPageOpenedAnyway(otherSite, isPrivate: true))
        await blocker.waitForPendingSaves()
        #expect(await saved.openedPages == ["example.com"])

        // Another site still gets the pages list.
        blocker.apply(to: controller, forMainFrameURL: otherSite)
        await #expect(throws: (any Error).self) { try await probe.load(otherSite) }

        // Forgotten in Site Settings: the page is blocked again.
        blocker.forgetOpenedPage(host: "example.com")
        blocker.apply(to: controller, forMainFrameURL: blocked)
        await #expect(throws: (any Error).self) { try await probe.load(blocked) }
    }

    /// A folder with `lists` (name, JSON, kind) and their manifest, as `ContentBlocker` reads it.
    static func writeLists(_ lists: [(name: String, json: String, kind: String?)]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plain-cb-lists-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var entries: [RuleListManifest.List] = []
        for list in lists {
            let data = Data(list.json.utf8)
            try data.write(to: directory.appendingPathComponent(list.name + ".json"))
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            entries.append(.init(
                name: list.name, file: list.name + ".json", sha256: hash, ruleCount: 1,
                kind: list.kind.flatMap(RuleListManifest.Kind.init(rawValue:)) ?? .blocking))
        }
        try JSONEncoder().encode(RuleListManifest(lists: entries)).write(to: directory.appendingPathComponent("manifest.json"))
        return directory
    }

    static let adv = #"{"trigger":{"url-filter":"\\.com\\/adv\\/"},"action":{"type":"block"}}"#
    static let topFrame = #"{"trigger":{"url-filter":".*","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"ignore-previous-rules"}}"#
    static let hide = #"{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".adv-hide"}}"#
    static let siteHide = #"{"trigger":{"url-filter":".*","if-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".adv-hide"}}"#
    static let blockedPageRule = #"{"trigger":{"url-filter":"\\/blocked-page","resource-type":["document"]},"action":{"type":"block"}}"#
}

/// One web view with one compiled list, loading pages from the `plaintest` scheme offline. Every
/// page has an image and an iframe under `/adv/` and an element with class `adv-hide`.
@MainActor final class TopFrameProbe: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    struct Result {
        var requested: [URL]
        var adImageLoaded: Bool
        var hidden: Bool
    }

    static let scheme = "plaintest"
    static let adImage = URL(string: "\(scheme)://img.example.com/adv/banner.png")!
    static let adFrame = URL(string: "\(scheme)://frames.example.com/adv/frame.html")!

    private static let page = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <div id="hide" class="adv-hide">ad</div>
        <img id="ad" src="\(adImage.absoluteString)">
        <iframe src="\(adFrame.absoluteString)"></iframe>
        </body></html>
        """
    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")!

    private let storeURL: URL?
    private var webView: WKWebView!
    private var requested: [URL] = []
    private var finished: CheckedContinuation<Void, any Error>?

    /// A web view with `json` compiled and attached.
    convenience init(json: String) async throws {
        let (store, url) = try makeTemporaryStore()
        let list = try #require(try await store.compileContentRuleList(forIdentifier: "top-frame-test", encodedContentRuleList: json))
        let controller = WKUserContentController()
        controller.add(list)
        self.init(controller: controller, storeURL: url)
    }

    /// A web view on `controller`, whose lists the caller manages.
    init(controller: WKUserContentController, storeURL: URL? = nil) {
        self.storeURL = storeURL
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        webView.navigationDelegate = self
    }

    func cleanUp() {
        if let storeURL { removeStore(at: storeURL) }
    }

    func load(_ url: URL) async throws -> Result {
        requested = []
        try await withCheckedThrowingContinuation { continuation in
            finished = continuation
            webView.load(URLRequest(url: url))
        }
        // `didFinish` comes after the load event, so the image and the iframe have loaded or failed.
        let values = try await webView.evaluateJavaScript("""
            [document.getElementById('ad').naturalWidth > 0,
             getComputedStyle(document.getElementById('hide')).display === 'none']
            """) as? [Bool] ?? []
        guard values.count == 2 else { throw URLError(.cannotParseResponse) }
        return Result(requested: requested, adImageLoaded: values[0], hidden: values[1])
    }

    // MARK: WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        requested.append(url)
        let isImage = url.pathExtension == "png"
        let data = isImage ? Self.png : Data((url.lastPathComponent == "frame.html" ? "<p>frame</p>" : Self.page).utf8)
        urlSchemeTask.didReceive(URLResponse(
            url: url, mimeType: isImage ? "image/png" : "text/html",
            expectedContentLength: data.count, textEncodingName: isImage ? nil : "utf-8"))
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished?.resume()
        finished = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finished?.resume(throwing: error)
        finished = nil
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
    ) {
        finished?.resume(throwing: error)
        finished = nil
    }
}
