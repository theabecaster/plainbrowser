#if canImport(UIKit)
import BrowserCore
import Foundation
import Reader
@testable import ShellUI
import Testing
import UIKit
import WebEngine
import WebKit

/// Reader loads an article's pictures and media under the rules of the article's own page.
@MainActor
@Suite(.serialized) struct ReaderRulesTests {
    /// A list that stops loads and one that hides, for every site but the ones in `off`.
    final class Rules: UserContentRules {
        let list: WKContentRuleList
        let hiding: WKContentRuleList
        var off: Set<String> = []
        private(set) var attached: Set<ObjectIdentifier> = []
        private(set) var asked: [(url: URL?, isPrivate: Bool)] = []

        init(_ json: String) async throws {
            let store = try #require(WKContentRuleListStore(
                url: FileManager.default.temporaryDirectory.appending(path: "plain-rr-\(UUID().uuidString)")
            ))
            list = try #require(try await store.compileContentRuleList(forIdentifier: "one", encodedContentRuleList: json))
            hiding = try #require(try await store.compileContentRuleList(
                forIdentifier: "hiding",
                encodedContentRuleList: ##"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":"#notice"}}]"##))
        }

        func apply(to controller: WKUserContentController, forMainFrameURL url: URL?, isPrivate: Bool) {
            applyLoadRules(to: controller, forMainFrameURL: url, isPrivate: isPrivate)
            controller.remove(hiding)
            if attached.contains(ObjectIdentifier(controller)) { controller.add(hiding) }
        }

        func applyLoadRules(to controller: WKUserContentController, forMainFrameURL url: URL?, isPrivate: Bool) {
            asked.append((url, isPrivate))
            let id = ObjectIdentifier(controller)
            if let host = url?.host(), off.contains(host) {
                if attached.remove(id) != nil { controller.remove(list) }
            } else if attached.insert(id).inserted {
                controller.add(list)
            }
        }

        func release(_ controller: WKUserContentController) {
            if attached.remove(ObjectIdentifier(controller)) != nil { controller.remove(list) }
        }
    }

    final class Scroll: NSObject, UIScrollViewDelegate {}

    @MainActor struct World {
        let server: HeldPageServer
        let rules: Rules
        let pool: WebViewPool
        let window: UIWindow
        let container: UIView
        let scroll = Scroll()

        init(_ json: String, pageScripts: (any PageScripts)? = nil) async throws {
            server = try await HeldPageServer()
            server.release()
            rules = try await Rules(json)
            pool = WebViewPool(dataStore: .nonPersistent(), contentRules: rules, pageScripts: pageScripts, sessionCookies: { _ in nil })
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 780))
            container = UIView(frame: window.bounds)
            let root = UIViewController()
            root.view.addSubview(container)
            window.rootViewController = root
            window.isHidden = false
        }

        func end() {
            window.isHidden = true
            server.stop()
        }

        func picture(_ path: String, host: String = "127.0.0.1") -> String {
            "http://\(host):\(server.url("/").port!)\(path)"
        }

        /// The page in a tab, from its text, at `/article` of 127.0.0.1.
        func page(_ pictures: [String]) async throws -> WKWebView {
            let words = String(repeating: "Plain words that make a paragraph long enough to be read as an article, one after another. ", count: 4)
            let body = (0..<12).map { "<p>\(words) \($0).</p>" + ($0 < pictures.count ? #"<p><img src="\#(pictures[$0])"></p>"# : "") }.joined()
            let tab = pool.makeTab()
            pool.attach(tab, to: container)
            let page = try #require(pool.webView(for: tab))
            page.loadHTMLString(
                "<html><head><title>First</title></head><body><article><h1>First</h1>\(body)</article></body></html>",
                baseURL: server.url("/article"))
            try await ReaderRulesTests.until("the page") { !page.isLoading && page.title == "First" }
            return page
        }

        func reader(_ article: ReaderArticle, isPrivate: Bool = false) async throws -> ReaderPresenter {
            let presenter = ReaderPresenter()
            var isShown = false
            presenter.onShown = { isShown = true }
            presenter.prepare(pool: pool, pageURL: article.url, isPrivate: isPrivate, profile: Profile.defaultID, in: container, scrollDelegate: scroll)
            try await presenter.show(article)
            try await ReaderRulesTests.until("the reader") { isShown }
            return presenter
        }
    }

    static func until(_ what: String, _ condition: () async throws -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(20)
        while !(try await condition()) {
            try #require(ContinuousClock.now < limit, "waited too long for \(what)")
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { next.resume() }
            }
        }
    }

    private static let blocking = #"[{"trigger":{"url-filter":"/blocked"},"action":{"type":"block"}}]"#

    @Test func aPictureThePageMayNotAskForIsNotAskedForInReader() async throws {
        let world = try await World(Self.blocking)
        defer { world.end() }
        let page = try await world.page([world.picture("/blocked.png", host: "localhost"), world.picture("/free.png", host: "localhost")])
        #expect(!world.server.paths.contains("/blocked.png") && world.server.paths.contains("/free.png"))
        let article = try #require(try await ReaderExtractor().article(in: page))
        #expect(article.contentHTML.contains("/blocked.png"))
        let presenter = try await world.reader(article)
        #expect(!world.server.paths.contains("/blocked.png"), "asked for: \(world.server.paths)")
        presenter.close(animated: false)
    }

    /// The same for a private tab, and where the site's own choice is no blocking.
    @Test func readerFollowsTheSitesChoiceAndThePrivateTab() async throws {
        let world = try await World(Self.blocking)
        defer { world.end() }
        func article(_ name: String) -> ReaderArticle {
            ReaderArticle(
                title: name, contentHTML: #"<p>x</p><p><img src="\#(world.picture("/blocked-\(name).png"))"></p>"#, textLength: 1,
                url: world.server.url("/article"))
        }
        let inPrivate = try await world.reader(article("private"), isPrivate: true)
        #expect(world.rules.asked.last?.isPrivate == true && world.rules.asked.last?.url == world.server.url("/article"))
        #expect(!world.server.paths.contains("/blocked-private.png"))
        inPrivate.close(animated: false)
        #expect(world.rules.attached.isEmpty)

        world.rules.off = ["127.0.0.1"]
        let off = try await world.reader(article("off"))
        #expect(world.server.paths.contains("/blocked-off.png"))
        off.close(animated: false)

        world.rules.off = []
        let faded = try await world.reader(article("faded"))
        let view = try #require(faded.webView)
        faded.close(animated: true)
        #expect(view.superview != nil && world.rules.attached.count == 1, "on screen, it keeps its rules")
        try await Self.until("the view to go") { view.superview == nil }
        #expect(world.rules.attached.isEmpty)
    }

    @Test func aStoppedPictureLeavesNothingBehind() async throws {
        let world = try await World(Self.blocking)
        defer { world.end() }
        let blocked = world.picture("/blocked.png")
        func content(_ pictures: Bool) -> String {
            func media(_ html: String) -> String { pictures ? html : "" }
            return """
                <p>One.</p>\(media(#"<p><a href="https://example.com/"><img src="\#(blocked)" width="300" height="200" alt="A chart"></a></p>"#))
                <p>Two \(media(#"<img src="\#(blocked)" alt="x">"#)) three.</p>
                <figure>\(media(#"<picture><source srcset="\#(blocked)?2"><img src="\#(blocked)?3" width="300" height="200"></picture>"#))<figcaption>Words below.</figcaption></figure>
                \(media(#"<figure><video controls><source src="\#(blocked)?a"><source src="\#(blocked)?b"></video></figure>"#))
                \(media(#"<div><video controls src="\#(blocked)?c"></video></div>"#))
                \(media(#"<div><video controls><source src="\#(blocked)?d"><source src="\#(world.picture("/film"))" type="video/none"></video></div>"#))
                <p>Four.</p>
                """
        }
        let height = "return document.querySelector('.content').getBoundingClientRect().height"
        func article(_ html: String) -> ReaderArticle {
            ReaderArticle(title: "T", contentHTML: html, textLength: 1, url: world.server.url("/article"))
        }
        let plain = try await world.reader(article(content(false)))
        let wanted = try #require(try await plain.webView?.callAsyncJavaScript(height, contentWorld: .defaultClient) as? Double)
        plain.close(animated: false)
        let stopped = try await world.reader(article(content(true)))
        let page = try #require(stopped.webView)
        func left() async throws -> String? {
            try await page.callAsyncJavaScript(
                "return [...document.querySelectorAll('img, video, picture, source, a')].map((one) => one.outerHTML).join()",
                contentWorld: .defaultClient) as? String
        }
        try await Self.until("what was stopped to leave") { try await left() == "" }
        #expect(try await page.callAsyncJavaScript(height, contentWorld: .defaultClient) as? Double == wanted)
        stopped.close(animated: false)
    }

    /// The network's failures look as they do on any page.
    @Test func aPictureThatOnlyFailedStays() async throws {
        let world = try await World(Self.blocking)
        defer { world.end() }
        let closed = try await HeldPageServer()
        let refused = closed.url("/refused").absoluteString
        closed.stop()
        world.server.pages = ["/text.png": "no picture", "/text.mp4": "no film"]
        let failing = [world.picture("/text.png"), world.picture("/dropped.png"), refused + ".png"]
        let films = [world.picture("/text.mp4"), world.picture("/dropped.mp4"), refused + ".mp4"]
        let html = failing.map { #"<p><img src="\#($0)" alt="A"></p>"# }.joined()
            + films.map { #"<p><video controls src="\#($0)"></video></p><p><video controls><source src="\#($0)?s"></video></p>"# }.joined()
            + #"<p><video controls><source src="\#(world.picture("/blocked.mp4"))"><source src="\#(films[0])?next"></video></p>"#
        let other = try await world.reader(ReaderArticle(title: "T", contentHTML: "<p>x</p>" + html, textLength: 1, url: world.server.url("/article")))
        let view = try #require(other.webView)
        try await Self.until("every load to fail") {
            try await view.callAsyncJavaScript("""
                return [...document.querySelectorAll('img')].every((one) => one.complete)
                  && [...document.querySelectorAll('video')].every((one) => one.networkState === one.NETWORK_NO_SOURCE);
                """, contentWorld: .defaultClient) as? Bool == true
        }
        // Nothing reports that no picture is taken out: a wrong removal comes with the failure, after
        // one more ask.
        try await Task.sleep(for: .milliseconds(500))
        let left = try await view.callAsyncJavaScript(
            "return [...document.querySelectorAll('img, video')].map((one) => (one.currentSrc || one.src || one.firstChild.src).replace(/^.*\\//, ''))",
            contentWorld: .defaultClient) as? [String] ?? []
        #expect(left.count == 10, "left: \(left)")
        other.close(animated: false)
    }

    /// Pictures of the article's own host and of another one, for each kind of condition the lists use.
    @Test(arguments: [
        ("", ""),
        (#","resource-type":["image"]"#, ""),
        (#","load-type":["third-party"]"#, ""),
        (#","load-type":["first-party"]"#, ""),
        (#","if-domain":["*127.0.0.1"]"#, ""),
        (#","unless-domain":["*127.0.0.1"]"#, ""),
        (#","if-frame-url":["^[^:]+://+([^:/]+\\.)?127\\.0\\.0\\.1([/:?#].*)?$"]"#, ""),
        (#","unless-frame-url":["^[^:]+://+([^:/]+\\.)?127\\.0\\.0\\.1([/:?#].*)?$"]"#, ""),
        ("", #","load-type":["first-party"]"#),
        ("", #","if-domain":["*127.0.0.1"]"#),
    ])
    func aRuleHoldsInReaderAsOnThePage(blocks: String, allows: String) async throws {
        var rules = #"{"trigger":{"url-filter":"/pic"\#(blocks)},"action":{"type":"block"}}"#
        if !allows.isEmpty { rules += #",{"trigger":{"url-filter":"/pic"\#(allows)},"action":{"type":"ignore-previous-rules"}}"# }
        let world = try await World("[\(rules)]")
        defer { world.end() }
        func pictures(_ place: String) -> [String] {
            [world.picture("/pic-own-\(place)"), world.picture("/pic-other-\(place)", host: "localhost")]
        }
        func asked(_ place: String) -> [String] {
            ["own", "other"].filter { world.server.paths.contains("/pic-\($0)-\(place)") }
        }
        _ = try await world.page(pictures("page"))
        let html = pictures("reader").map { #"<p>x</p><p><img src="\#($0)"></p>"# }.joined()
        let presenter = try await world.reader(ReaderArticle(title: "T", contentHTML: html, textLength: 1, url: world.server.url("/article")))
        #expect(asked("reader") == asked("page"), "\(rules)")
        presenter.close(animated: false)
    }

    /// What a rule hides on the page would be a piece of the article in Reader.
    @Test func aHidingRuleTakesNoTextFromReader() async throws {
        let world = try await World(Self.blocking)
        defer { world.end() }
        let shown = "return getComputedStyle(document.getElementById('notice')).display"
        let html = #"<p>x</p><section id="notice"><p>Words of the article.</p></section>"#
        let page = try await world.page([])
        _ = try await page.callAsyncJavaScript("document.body.innerHTML = html", arguments: ["html": html], contentWorld: .defaultClient)
        #expect(try await page.callAsyncJavaScript(shown, contentWorld: .defaultClient) as? String == "none")
        let presenter = try await world.reader(ReaderArticle(title: "T", contentHTML: html, textLength: 1, url: world.server.url("/article")))
        #expect(try await presenter.webView?.callAsyncJavaScript(shown, contentWorld: .defaultClient) as? String == "block")
        presenter.close(animated: false)
    }
}
#endif
