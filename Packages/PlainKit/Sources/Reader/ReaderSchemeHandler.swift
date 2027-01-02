import DesignSystem
import Foundation
import os
import PerfSignposts
#if canImport(UIKit)
import UIKit
#endif
import WebKit

/// Serves the reader page and its stylesheet from the `plain-reader:` scheme, with no network. Call
/// `install(in:)` on the configuration before the pool creates the reader web view.
@MainActor public final class ReaderSchemeHandler: NSObject, WKURLSchemeHandler {
    /// How many rendered pages to keep, so back and forward in the reader view still load.
    private static let keptPages = 4

    private let renderer = ReaderRenderer()
    private var pages: [String: Data] = [:]
    private var pageOrder: [String] = []
    private var stylesheet: Data?
    /// Paper tile requests still waiting for their tile; WebKit may stop one meanwhile.
    private var running: Set<ObjectIdentifier> = []
    /// The latest `show` per web view. An older call that finishes later never loads.
    private var latestShow: [ObjectIdentifier: UUID] = [:]
    /// Whether each kept page was rendered with the paper flattened (Reduce Transparency).
    private var pageFlat: [String: Bool] = [:]
    /// To follow Reduce Transparency while the pages show.
    private let shownIn = NSHashTable<WKWebView>.weakObjects()
    /// The setting as the reader follows it: read from the system, or set by tests.
    private(set) var reduceTransparency: Bool
    /// Tests only: lets an older `show` finish after a newer one.
    var delayBeforeLoad: ((ReaderArticle) -> Duration?)?
    private var observer: (any NSObjectProtocol)?

    public override init() {
        #if canImport(UIKit)
        reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
        #else
        reduceTransparency = false
        #endif
        super.init()
        #if canImport(UIKit)
        observer = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setReduceTransparency(UIAccessibility.isReduceTransparencyEnabled) }
        }
        #endif
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// The pages on screen switch at once by their root class, without a reload. The page's
    /// JavaScript is off; this runs in the reader's own world.
    func setReduceTransparency(_ on: Bool) {
        guard on != reduceTransparency else { return }
        reduceTransparency = on
        let world = WKContentWorld.world(name: ReaderWorld.contentWorldName)
        for webView in shownIn.allObjects where ReaderRenderer.isReaderURL(webView.url) {
            webView.callAsyncJavaScript(
                "document.documentElement.classList.toggle(name, on)",
                arguments: ["name": ReaderRenderer.reduceTransparencyClass, "on": on], in: nil, in: world
            ) { _ in }
        }
    }

    /// The class is the template's first `class="…"`, on `<html>`, before any article text.
    static func settingClass(in page: Data, flat: Bool) -> Data {
        let name = ReaderRenderer.reduceTransparencyClass
        let from = Data((flat ? "class=\"\"" : "class=\"\(name)\"").utf8)
        let to = Data((flat ? "class=\"\(name)\"" : "class=\"\"").utf8)
        guard let range = page.range(of: from) else { return page }
        var out = page
        out.replaceSubrange(range, with: to)
        return out
    }

    /// Turns page JavaScript off: the reader page needs none, and the article HTML came from
    /// another site.
    @discardableResult
    public static func install(in configuration: WKWebViewConfiguration) -> ReaderSchemeHandler {
        let handler = ReaderSchemeHandler()
        configuration.setURLSchemeHandler(handler, forURLScheme: ReaderRenderer.scheme)
        // Its own preferences object: a copied configuration shares `defaultWebpagePreferences`
        // with the one it was copied from, so changing it in place would turn JavaScript off for
        // every page loaded after the reader opened once.
        let page = WKWebpagePreferences()
        page.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences = page
        configuration.userContentController.addUserScript(stoppedMedia)
        return handler
    }

    /// When a newer `show` for the same web view started meanwhile, or the task was cancelled, this
    /// one loads nothing and throws `CancellationError`.
    public func show(_ article: ReaderArticle, in webView: WKWebView) async throws {
        let signposter = Signposts.signposter
        let state = signposter.beginInterval(Signposts.readerShow)
        defer { signposter.endInterval(Signposts.readerShow, state) }

        let key = ObjectIdentifier(webView)
        let request = UUID()
        latestShow[key] = request

        let flat = reduceTransparency
        async let html = renderer.pageData(for: article, reduceTransparency: flat)
        async let css = ReaderResources.stylesheet()
        let (page, sheet) = try await (html, css)
        stylesheet = sheet
        if let delay = delayBeforeLoad?(article) { try? await Task.sleep(for: delay) }
        guard latestShow[key] == request, !Task.isCancelled else { throw CancellationError() }
        latestShow[key] = nil

        let id = request.uuidString
        pages[id] = page
        pageFlat[id] = flat
        pageOrder.append(id)
        while pageOrder.count > Self.keptPages {
            let old = pageOrder.removeFirst()
            pages[old] = nil
            pageFlat[old] = nil
        }
        shownIn.add(webView)

        webView.load(URLRequest(url: Self.pageURL(id, of: article.url)))
    }

    /// Under the host of the article's page: content rules tell the page's own pictures from other
    /// sites' by it, and find the exceptions made for the site.
    static func pageURL(_ id: String, of page: URL?) -> URL {
        var parts = URLComponents()
        parts.scheme = ReaderRenderer.scheme
        let source = page.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: true) }
        parts.encodedHost = source?.encodedHost.flatMap { $0.isEmpty ? nil : $0 } ?? "article"
        parts.port = source?.port
        parts.path = "/" + id
        return parts.url ?? URL(string: "\(ReaderRenderer.scheme)://article/\(id)")!
    }

    /// A picture or film a content rule stopped goes, with what it alone filled; one that failed on
    /// the network stays. WebKit refuses a stopped load at once: a second image of the address is
    /// `complete` in the same call, and a second film has no source when its load starts.
    private static let stoppedMedia = WKUserScript(source: """
        const isStopped = (url) => {
          const again = new Image();
          again.src = url;
          const stopped = again.complete;
          again.removeAttribute('src');
          return stopped;
        };
        const isFilmStopped = (url) => new Promise((done) => {
          const again = document.createElement('video');
          again.addEventListener('loadstart', () => {
            done(again.networkState === again.NETWORK_NO_SOURCE);
            again.removeAttribute('src');
            again.load();
          }, { once: true });
          again.src = url;
        });
        const remove = (gone) => {
          let around = gone.parentElement;
          gone.remove();
          while (around && !around.matches('.content, td, th') && !around.textContent.trim()
                 && !around.querySelector('img, picture, video, audio, svg, hr')) {
            const next = around.parentElement;
            around.remove();
            around = next;
          }
        };
        addEventListener('error', async (event) => {
          const failed = event.target;
          if (!event.isTrusted || !(failed instanceof Element)) return;
          if (failed.matches('img')) {
            const url = failed.currentSrc || failed.src;
            if (/^https?:/i.test(url) && isStopped(url)) remove(failed.closest('picture') || failed);
            return;
          }
          const film = failed.closest('video, audio');
          if (!film || film.networkState !== film.NETWORK_NO_SOURCE) return;
          // WebKit asks for no source of a type it cannot play.
          const urls = (film.src ? [film] : [...film.querySelectorAll('source')].filter((one) => !one.type || film.canPlayType(one.type)))
            .map((one) => one.src);
          if (!urls.length || !urls.every((url) => /^https?:/i.test(url))) return;
          const stopped = await Promise.all(urls.map(isFilmStopped));
          if (stopped.every(Boolean) && film.isConnected) remove(film);
        }, true);
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .world(name: ReaderWorld.contentWorldName))

    // MARK: WKURLSchemeHandler

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let body: Data?
        let type: String
        switch (url.host(), url.path()) {
        case ("reader", "/paper-day.png"), ("reader", "/paper-night.png"):
            // Made per request, off the main thread; answered unless WebKit stopped the task.
            let sheet: PaperTexture.Sheet = url.path() == "/paper-day.png" ? .day : .night
            let id = ObjectIdentifier(urlSchemeTask)
            running.insert(id)
            Task {
                let tile = try? await ReaderResources.paperTile(sheet)
                guard running.remove(id) != nil else { return }
                respond(to: urlSchemeTask, url: url, body: tile, type: "image/png")
            }
            return
        case ("reader", "/reader.css"):
            body = stylesheet
            type = "text/css; charset=utf-8"
        case (_, let path) where pages[String(path.dropFirst())] != nil:
            let id = String(path.dropFirst())
            body = pages[id].map { page in
                // A kept page (back or forward in the reader) rendered before the setting changed.
                guard let flat = pageFlat[id], flat != reduceTransparency else { return page }
                return Self.settingClass(in: page, flat: reduceTransparency)
            }
            type = "text/html; charset=utf-8"
        default:
            body = nil
            type = ""
        }
        respond(to: urlSchemeTask, url: url, body: body, type: type)
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        running.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func respond(to urlSchemeTask: any WKURLSchemeTask, url: URL, body: Data?, type: String) {
        guard let body else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": type,
            "Content-Length": String(body.count),
            "Content-Security-Policy": ReaderRenderer.contentSecurityPolicy,
        ])!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(body)
        urlSchemeTask.didFinish()
    }
}
