#if canImport(UIKit)
import BrowserCore
import Foundation
import QuickLook
import Testing
import UIKit
import UniformTypeIdentifiers
import WebKit
@testable import WebEngine

/// Link menus, page zoom, find, PDFs, Quick Look and media state (docs/plan.md, M4).
@Suite(.serialized) @MainActor
struct CompletenessTests {
    // MARK: Link context menu

    @Test func webLinkMenuHasOpenCopyShareAndDownloadWithAPreview() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        let link = harness.server.url("/b")

        let menu = try #require(await harness.pool.linkMenu(for: link, in: tab))
        #expect(menu.sections == [[.openInNewTab, .openInPrivateTab, .openInBackground], [.copyLink, .share], [.downloadLinkedFile]])
        #expect(menu.hasPreview)
        #expect(menu.element.imageURL == nil)
        let titles = menu.menu { _ in }.children.compactMap { $0 as? UIMenu }.map { $0.children.map(\.title) }
        #expect(titles == [["Open in New Tab", "Open in Private Tab", "Open in Background"], ["Copy Link", "Share"], ["Download File"]])

        // The shell says a second pane is on screen.
        harness.host.hasOtherPane = true
        let split = try #require(await harness.pool.linkMenu(for: link, in: tab))
        #expect(split.sections[0] == [.openInNewTab, .openInPrivateTab, .openInBackground, .openInOtherPane])
    }

    @Test func pressedImageInALinkAddsImageItems() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        _ = try await harness.evaluate(M4Pages.press("#pic"), in: tab)

        let menu = try #require(await harness.pool.linkMenu(for: harness.server.url("/b"), in: tab))
        #expect(menu.element.imageURL == harness.server.url("/image.png"))
        #expect(menu.sections.last == M4Pages.imageItems)
        #expect(menu.items.contains(.openInNewTab))
    }

    @Test func imageWithoutALinkGetsOnlyImageItems() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        _ = try await harness.evaluate(M4Pages.press("#lone"), in: tab)

        let menu = try #require(await harness.pool.linkMenu(for: nil, in: tab))
        #expect(menu.sections == [M4Pages.imageItems])
        #expect(!menu.hasPreview)
    }

    @Test func imageFromAnotherPressIsIgnored() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        // The last finger down was on the image inside /b's link; the menu is for another link.
        _ = try await harness.evaluate(M4Pages.press("#pic"), in: tab)
        let menu = try #require(await harness.pool.linkMenu(for: harness.server.url("/a"), in: tab))
        #expect(menu.element.imageURL == nil)
        // An unlinked image pressed last is not a link's image either (a press inside an iframe
        // never reaches the main document).
        _ = try await harness.evaluate(M4Pages.press("#lone"), in: tab)
        let framed = try #require(await harness.pool.linkMenu(for: harness.server.url("/b"), in: tab))
        #expect(framed.element.imageURL == nil)
    }

    @Test func pressInAnIframeHidesTheMainFramesOlderImage() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/framed")
        _ = try await harness.evaluate(M4Pages.press("#lone"), in: tab)
        // Before any iframe press, the unlinked image counts.
        #expect(try #require(await harness.pool.linkMenu(for: nil, in: tab)).element.imageURL != nil)

        try await Task.sleep(for: .milliseconds(5))
        _ = try await harness.evaluate("""
            document.querySelector('iframe').contentDocument.body
              .dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })); 0
            """, in: tab)
        let slot = try #require(harness.pool.slot(for: tab))
        try await waitUntil("iframe press reported") { slot.lastSubframePress > 0 }
        #expect(await harness.pool.linkMenu(for: nil, in: tab) == nil)
    }

    @Test func imageInAnIframeAddsImageItems() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/framed-linked")
        try await waitUntil("frame loaded") { harness.server.requests.contains { $0.path == "/linked" } }
        try await Task.sleep(for: .milliseconds(200))
        let slot = try #require(harness.pool.slot(for: tab))

        // The linked image inside the iframe: its link's menu gets the image items.
        _ = try await harness.evaluate(M4Pages.pressInFrame("#pic"), in: tab)
        try await waitUntil("iframe press reported") { slot.lastSubframeImage != nil }
        let linked = try #require(await harness.pool.linkMenu(for: harness.server.url("/b"), in: tab))
        #expect(linked.element.imageURL == harness.server.url("/image.png"))
        #expect(linked.sections.last == M4Pages.imageItems)
        // Another link's menu is not for that image.
        #expect(try #require(await harness.pool.linkMenu(for: harness.server.url("/a"), in: tab)).element.imageURL == nil)

        // The unlinked image in the frame: image items alone.
        try await Task.sleep(for: .milliseconds(150))
        let before = slot.lastSubframePress
        _ = try await harness.evaluate(M4Pages.pressInFrame("#lone"), in: tab)
        try await waitUntil("second iframe press") { slot.lastSubframePress > before }
        #expect(try #require(await harness.pool.linkMenu(for: nil, in: tab)).sections == [M4Pages.imageItems])

        // A press on the main document after it is the menu's: the frame's image no longer counts.
        try await Task.sleep(for: .milliseconds(5))
        _ = try await harness.evaluate(M4Pages.press("#plain"), in: tab)
        #expect(await harness.pool.linkMenu(for: nil, in: tab) == nil)
    }

    /// A loaded simulator can take seconds from a test's press to its menu (imageInAnIframeAddsImageItems
    /// took 8.6 s instead of 3.3 s on a test Mac, 2026-12-10, and lost its press). The harness's
    /// window covers that: a menu built 2.1 s after the iframe's press, past the app's 2 s, still
    /// has the press's image. The press is backdated, as that menu would see it.
    @Test func aMenuBuiltLateStillHasTheTestsPress() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/framed-linked")
        try await waitUntil("frame loaded") { harness.server.requests.contains { $0.path == "/linked" } }
        let slot = try #require(harness.pool.slot(for: tab))
        let webView = try #require(harness.pool.existingWebView(for: tab))
        _ = try await scriptJSON(M4Pages.pressInFrame("#lone"), in: webView, world: .page)
        try await waitUntil("iframe press reported") { slot.lastSubframeImage != nil }
        slot.lastSubframePress = Date().timeIntervalSince1970 * 1_000 - 2_100
        #expect(try #require(await harness.pool.linkMenu(for: nil, in: tab)).sections == [M4Pages.imageItems])
    }

    /// The window is the pool's, for an iframe's press and the main document's. Presses are
    /// backdated, not waited out: 5 min old counts in a 30 min window (a fixed 2 s or 60 s would
    /// drop it), 45 min old does not (the harness's own 1 h would keep it). Margins of 25 and 15
    /// min dwarf any delay a loaded simulator adds.
    @Test func thePoolsWindowDecidesWhichPressesCount() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        harness.pool.pressRecency = .seconds(1_800)
        let tab = try await harness.loadedTab("/framed-linked")
        try await waitUntil("frame loaded") { harness.server.requests.contains { $0.path == "/linked" } }
        let slot = try #require(harness.pool.slot(for: tab))
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let now = { Date().timeIntervalSince1970 * 1_000 }
        let recent = 300_000.0, old = 2_700_000.0

        // An iframe's unlinked image: image items while the press is in the window, none after.
        _ = try await scriptJSON(M4Pages.pressInFrame("#lone"), in: webView, world: .page)
        try await waitUntil("iframe press reported") { slot.lastSubframeImage != nil }
        slot.lastSubframePress = now() - recent
        #expect(try #require(await harness.pool.linkMenu(for: nil, in: tab)).sections == [M4Pages.imageItems])
        slot.lastSubframePress = now() - old
        #expect(await harness.pool.linkMenu(for: nil, in: tab) == nil)

        // The main document's linked image: the page's query reads the window it is given. Asked
        // directly (`scriptJSON`: an error or no answer throws), so the null below is the
        // query's own answer: the proof of expiry (a menu without the image could also mean the
        // page never answered).
        _ = try await scriptJSON(M4Pages.press("#pic"), in: webView, world: .page)
        let backdate = "globalThis.__plainPressedAt = Date.now() - age; return 0"
        let query = { try await scriptJSON(
            UserScripts.pressedImageQuery, ["within": harness.pool.pressRecencyMilliseconds], in: webView
        ) }
        let image = harness.server.url("/image.png")
        _ = try await scriptJSON(backdate, ["age": recent], in: webView)
        let answer = try JSONSerialization.jsonObject(with: Data(try await query().utf8)) as? [String: Any]
        #expect(answer?["src"] as? String == image.absoluteString)
        // The pool passes its window: the menu has the image.
        #expect(try #require(await harness.pool.linkMenu(for: harness.server.url("/b"), in: tab)).element.imageURL == image)
        _ = try await scriptJSON(backdate, ["age": old], in: webView)
        #expect(try await query() == "null")
        #expect(try #require(await harness.pool.linkMenu(for: harness.server.url("/b"), in: tab)).element.imageURL == nil)
    }

    @Test func pressesAPageDispatchesDoNotCount() async throws {
        let harness = try await Harness(syntheticPresses: false, route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/framed-linked")
        try await waitUntil("frame loaded") { harness.server.requests.contains { $0.path == "/linked" } }
        try await Task.sleep(for: .milliseconds(200))
        let webView = try #require(harness.pool.existingWebView(for: tab))
        // A real press on the main document's image, as the engine's listener records one.
        _ = try await webView.callAsyncJavaScript("""
            globalThis.__plainPressed = document.querySelector('#pic');
            globalThis.__plainPressedAt = Date.now();
            """, arguments: [:], in: nil, contentWorld: UserScripts.world)
        // The page then fakes presses elsewhere, here and in its iframe, to hide the image items.
        _ = try await harness.evaluate(M4Pages.press("#plain"), in: tab)
        _ = try await harness.evaluate(M4Pages.pressInFrame("#pic"), in: tab)
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.pool.slot(for: tab)?.lastSubframePress == 0, "a dispatched press in a frame is not reported")
        let menu = try #require(await harness.pool.linkMenu(for: harness.server.url("/b"), in: tab))
        #expect(menu.element.imageURL == harness.server.url("/image.png"))
    }

    /// That a page's dispatched press doesn't count is executed in `pressesAPageDispatchesDoNotCount`;
    /// here: real presses are the default, and a press counts only while it is recent.
    @Test func pressesAreRealByDefaultAndCountWhileRecent() {
        // Outside a UI test that asks for it, presses must be real.
        #expect(!UserScripts.allowsSyntheticPresses)
        // The app's window is 2 s, in the page clock's milliseconds, and a pool starts with it.
        #expect(EngineChoices.pressRecency == .seconds(2))
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-press-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = WebViewPool(
            dataStore: .nonPersistent(), thumbnailDirectory: directory.appending(path: "Thumbnails"),
            downloadDirectory: directory.appending(path: "Downloads")
        )
        #expect(pool.pressRecency == EngineChoices.pressRecency)
        let window = WebViewPool.milliseconds(EngineChoices.pressRecency)
        #expect(window == 2_000)
        #expect(WebViewPool.milliseconds(.milliseconds(300)) == 300)
        #expect(WebViewPool.milliseconds(.microseconds(1_500)) == 1.5)
        #expect(WebViewPool.isRecentPress(1_000, now: 2_500, within: window))
        #expect(WebViewPool.isRecentPress(1_000, now: 3_000, within: window))
        #expect(!WebViewPool.isRecentPress(1_000, now: 3_001, within: window))
        #expect(!WebViewPool.isRecentPress(0, now: 1_000, within: window))
        // The window given is the one used.
        #expect(!WebViewPool.isRecentPress(1_000, now: 1_301, within: 300))
    }

    @Test func playersOutsideTheDocumentCountAfterARefresh() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/media")
        _ = try await harness.evaluate("window.detached = new Audio('/tone.wav'); detached.loop = true; detached.play(); 0", in: tab)
        try await Task.sleep(for: .milliseconds(500))
        await tab.refreshMediaState()
        #expect(tab.isPlayingMedia && tab.isBusy)
        _ = try await harness.evaluate("detached.pause(); 0", in: tab)
        try await Task.sleep(for: .milliseconds(300))
        await tab.refreshMediaState()
        #expect(!tab.isPlayingMedia)
    }

    @Test func appLinkMenuHasNoOpenItemsAndNoPreview() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        let mail = try #require(URL(string: "mailto:someone@example.com"))
        let menu = try #require(await harness.pool.linkMenu(for: mail, in: tab))
        #expect(menu.sections == [[.copyLink, .share]])
        #expect(!menu.hasPreview)
        #expect(await harness.pool.linkMenu(for: nil, in: tab) == nil)
    }

    @Test func linkActionsReachTheHostOrRunInTheEngine() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        let link = harness.server.url("/doc.pdf")
        let element = LinkElement(linkURL: link, imageURL: harness.server.url("/image.png"))
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        harness.pool.pasteboard = pasteboard

        harness.pool.perform(.openInBackground, on: element, in: tab)
        harness.pool.perform(.openInOtherPane, on: element, in: tab)
        #expect(harness.host.openedLinks.map(\.placement) == [.backgroundTab, .otherPane])
        #expect(harness.host.openedLinks.allSatisfy { $0.url == link })

        harness.pool.perform(.share, on: element, in: tab)
        #expect(harness.host.sharedLinks == [link])

        harness.pool.perform(.copyLink, on: element, in: tab)
        #expect(pasteboard.url == link)

        harness.pool.perform(.downloadLinkedFile, on: element, in: tab)
        try await waitUntil("linked file download") { !harness.host.endedDownloads.isEmpty }
        #expect(harness.host.endedDownloads[0].fileURL?.lastPathComponent == "doc.pdf")
        #expect(harness.host.endedDownloads[0].tabID == tab.id)

        harness.pool.perform(.copyImage, on: element, in: tab)
        try await waitUntil("copy image") { harness.host.completedLinkActions.contains { $0.action == .copyImage } }
        #expect(harness.host.completedLinkActions.last?.succeeded == true)
        #expect(pasteboard.data(forPasteboardType: UTType.png.identifier) == M4Pages.png)
    }

    /// A linked picture's menu takes WebKit's Copy Subject and Look Up, in that order, as its last
    /// section, only when WebKit titled and shows them (with nothing found, Look Up comes untitled).
    @Test func linkedPictureTakesWebKitsCopySubjectAndLookUp() {
        let element = LinkElement(linkURL: URL(string: "https://example.com/a")!, imageURL: URL(string: "https://example.com/p.png")!)
        let menu = LinkMenu(element: element, sections: [[.copyLink], [.copyImage]])
        func action(_ id: String, _ title: String, hidden: Bool = false) -> UIAction {
            UIAction(title: title, identifier: UIAction.Identifier(id), attributes: hidden ? .hidden : []) { _ in }
        }
        let found: [UIMenuElement] = [
            action("WKElementActionTypeOpen", "Open"),
            UIMenu(options: .displayInline, children: [
                action("WKElementActionTypeRevealImage", "Look Up"), action("WKElementActionTypeCopyCroppedImage", "Copy Subject"),
            ]),
        ]
        let titles = { (menu: UIMenu) in menu.children.map { ($0 as? UIMenu)?.children.map(\.title) ?? [] } }
        #expect(titles(menu.menu(suggested: found) { _ in }) == [["Copy Link"], ["Copy Image"], ["Copy Subject", "Look Up"]])
        let nothing: [UIMenuElement] = [action("WKElementActionTypeRevealImage", ""), action("WKElementActionTypeCopyCroppedImage", "Copy Subject", hidden: true)]
        #expect(titles(menu.menu(suggested: nothing) { _ in }) == [["Copy Link"], ["Copy Image"]])
        // A plain link never takes them.
        let link = LinkMenu(element: LinkElement(linkURL: element.linkURL, imageURL: nil), sections: [[.copyLink]])
        #expect(titles(link.menu(suggested: found) { _ in }) == [["Copy Link"]])
    }

    /// Copy Link and Share leave out the link's tracking parameters; the rest of it stays.
    @Test func copiedAndSharedLinksLeaveOutTrackingParameters() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        harness.pool.pasteboard = pasteboard
        let tracked = URL(string: "https://shop.example/item?id=4&utm_source=mail&fbclid=IwAR0")!
        let element = LinkElement(linkURL: tracked, imageURL: nil)

        harness.pool.perform(.copyLink, on: element, in: tab)
        #expect(pasteboard.url == URL(string: "https://shop.example/item?id=4"))
        harness.pool.perform(.share, on: element, in: tab)
        #expect(harness.host.sharedLinks == [URL(string: "https://shop.example/item?id=4")!])
        // Open in a new tab goes where the link goes, as it was.
        harness.pool.perform(.openInNewTab, on: element, in: tab)
        #expect(harness.host.openedLinks.map(\.url) == [tracked])
    }

    @Test func previewLoadsTheLinkInItsOwnWebView() async throws {
        let rules = RecordingRules()
        let harness = try await Harness(contentRules: rules, route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/linked")
        let link = harness.server.url("/b")
        var preview: UIViewController? = harness.pool.makeLinkPreview(link, isPrivate: false)
        let webView = try #require(preview?.view as? WKWebView)
        #expect(webView !== harness.pool.existingWebView(for: tab))
        #expect(webView.uiDelegate == nil && webView.navigationDelegate == nil)
        try await waitUntil("preview load") { webView.url == link && !webView.isLoading }
        let controller = ObjectIdentifier(webView.configuration.userContentController)
        #expect(rules.applied.contains { $0.controller == controller && $0.url == link })
        preview = nil
        #expect(rules.released.contains(controller))
    }

    // MARK: Page zoom

    @Test func zoomIsRememberedPerSiteAndAppliedOnCommit() async throws {
        let store = InMemorySitePageZoomStore()
        let harness = try await Harness(pageZooms: store, route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(tab.pageZoom == 1 && tab.zoomPercent == 100)

        tab.zoomIn()
        tab.zoomIn()
        #expect(tab.pageZoom == 1.25 && tab.zoomPercent == 125)
        #expect(webView.pageZoom == 1.25)
        #expect(store.pageZoom(forSite: "127.0.0.1") == 1.25)

        // Same site: kept.
        try await harness.load("/b", in: tab)
        #expect(webView.pageZoom == 1.25 && tab.pageZoom == 1.25)
        // A page with no site: 100%.
        tab.load(try #require(URL(string: "about:blank")))
        try await waitUntil("about:blank") { tab.url?.scheme == "about" && !tab.isLoading }
        #expect(webView.pageZoom == 1 && tab.pageZoom == 1)

        // Another tab on the same site starts at the remembered zoom.
        let other = harness.pool.makeTab()
        harness.pool.attach(other, to: harness.makePane(size: CGSize(width: 390, height: 780)))
        try await harness.load("/a", in: other)
        #expect(other.pageZoom == 1.25)
        #expect(try #require(harness.pool.existingWebView(for: other)).pageZoom == 1.25)

        other.resetZoom()
        #expect(other.pageZoom == 1)
        #expect(store.pageZoom(forSite: "127.0.0.1") == nil)

        // The ends of the steps.
        for _ in 0..<20 { other.zoomOut() }
        #expect(other.pageZoom == FixedChoices.pageZoomSteps.first)
        #expect(!other.canZoomOut && other.canZoomIn)
    }

    // MARK: Find

    @Test func findUsesTheSystemFindInteraction() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(webView.isFindInteractionEnabled)
        #expect(webView.findInteraction != nil)
        harness.window.makeKeyAndVisible()
        tab.beginFind()
        try await waitUntil("find bar", timeout: .seconds(5)) {
            webView.findInteraction?.isFindNavigatorVisible == true
        }
        webView.findInteraction?.dismissFindNavigator()

        // A tab that is not on screen can't show it.
        harness.pool.detach(tab)
        tab.beginFind()
        #expect(webView.findInteraction?.isFindNavigatorVisible != true)
    }

    // MARK: PDFs and Quick Look

    @Test func pdfTabIsDetectedAndSavesThroughDownloads() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/doc.pdf")
        #expect(tab.isPDF)

        tab.saveToDownloads()
        try await waitUntil("pdf saved") { !harness.host.endedDownloads.isEmpty }
        let download = harness.host.endedDownloads[0]
        let file = try #require(download.fileURL)
        #expect(file.lastPathComponent == "doc.pdf")
        #expect(FileManager.default.contents(atPath: file.path) == Pages.minimalPDF)
        #expect(!download.isInProgress && !download.isCancelled)

        try await harness.load("/a", in: tab)
        #expect(!tab.isPDF)
    }

    @Test func finishedDownloadIsAQuickLookItem() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        tab.load(harness.server.url("/report.pdf"))
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        let download = harness.host.endedDownloads[0]
        let file = try #require(download.fileURL)
        #expect(QLPreviewController.canPreview(file as NSURL))
        #expect(harness.pool.downloads.downloads.contains { $0 === download })
        #expect(download.progress.completedUnitCount == Int64(Pages.minimalPDF.count))
    }

    // MARK: Media

    /// Element fullscreen as Safari has it: never on an iPhone, on an iPad. (What a page then sees
    /// is executed in `pagesOnAnIPhoneSeeNoElementFullscreen`.)
    @Test func elementFullscreenFollowsTheDevice() {
        #expect(!EngineChoices.allowsElementFullscreen(on: .phone))
        #expect(EngineChoices.allowsElementFullscreen(on: .pad))
    }

    /// On an iPhone, a page sees no Fullscreen API, so a site's player falls back to the video's
    /// own fullscreen (the native player), as in Safari.
    @Test func pagesOnAnIPhoneSeeNoElementFullscreen() async throws {
        try #require(UIDevice.current.userInterfaceIdiom == .phone)
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let enabled = try await webView.evaluateJavaScript("document.fullscreenEnabled === true || document.webkitFullscreenEnabled === true")
        #expect(enabled as? Bool == false)
    }

    /// Muted playback plays but is not heard: the private lock waits only for what is heard
    /// (`FixedChoices.privateLockWaitsForMedia`), so a news site's muted autoplay never holds it.
    @Test func mutedPlaybackIsNotHeard() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/media")
        _ = try await harness.evaluate("document.getElementById('a').muted = true; document.getElementById('a').play(); 0", in: tab)
        try await waitUntil("playing") { tab.isPlayingMedia }
        try await Task.sleep(for: .milliseconds(400))
        await tab.refreshMediaState()
        #expect(tab.isPlayingMedia && !tab.isPlayingAudibly, "muted: playing, not heard")
        _ = try await harness.evaluate("document.getElementById('a').muted = false; 0", in: tab)
        try await waitUntil("heard") { tab.isPlayingAudibly }
        _ = try await harness.evaluate("document.getElementById('a').muted = true; 0", in: tab)
        try await waitUntil("muted again") { !tab.isPlayingAudibly }
    }

    @Test func playingMediaIsReportedAndKeepsTheTabFromBeingDiscarded() async throws {
        let harness = try await Harness(route: M4Pages.route)
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/media")
        #expect(!tab.isPlayingMedia && !tab.isBusy)

        // evaluateJavaScript counts as a user gesture, so audio may start.
        _ = try await harness.evaluate("document.getElementById('a').play(); 0", in: tab)
        try await waitUntil("playing") { tab.isPlayingMedia }
        #expect(tab.isBusy)

        // Push it out of the live tiers: it stays, because it plays.
        harness.pool.detach(tab)
        var others: [Tab] = []
        for _ in 0..<EngineChoices.maxWebViews {
            let other = harness.pool.makeTab()
            harness.pool.attach(other, to: harness.container)
            try await harness.load("/a", in: other)
            harness.pool.detach(other)
            others.append(other)
        }
        try await Task.sleep(for: .milliseconds(600))
        #expect(tab.tier == .suspended)
        #expect(harness.pool.existingWebView(for: tab) != nil)

        harness.pool.attach(tab, to: harness.container)
        _ = try await harness.evaluate("document.getElementById('a').pause(); 0", in: tab)
        try await waitUntil("paused") { !tab.isPlayingMedia }
        #expect(!tab.isBusy)

        // A new page starts silent.
        _ = try await harness.evaluate("document.getElementById('a').play(); 0", in: tab)
        try await waitUntil("playing again") { tab.isPlayingMedia }
        try await harness.load("/a", in: tab)
        #expect(!tab.isPlayingMedia)
    }
}

extension Harness {
    /// A new tab on the main pane with `path` loaded.
    func loadedTab(_ path: String) async throws -> Tab {
        let tab = pool.makeTab()
        pool.attach(tab, to: container)
        try await load(path, in: tab)
        return tab
    }
}

/// A script run as a function body (its `arguments` are its variables) in `world`, the engine's
/// by default, its value as JSON text ("null" for null). Throws when the script throws or WebKit
/// does not answer within `webKitWait`, so neither passes for a null and no test hangs on a page
/// that never answers.
@MainActor
func scriptJSON(
    _ script: String, _ arguments: [String: Any] = [:], in webView: WKWebView, world: WKContentWorld = UserScripts.world
) async throws -> String {
    let wrapped = "return JSON.stringify(await (async () => {\n\(script)\n})()) ?? 'undefined';"
    let box = ReplyBox()
    let reply = await withWebKitTimeout(fallback: ScriptReply.none, timeout: webKitWait) { done in
        box.deliver = done
        webView.callAsyncJavaScript(wrapped, arguments: arguments, in: nil, in: world) { result in
            switch result {
            case .success(let value):
                box.deliver?((value as? String).map(ScriptReply.json) ?? .failed("not text: \(String(describing: value))"))
            case .failure(let error): box.deliver?(.failed("\(error)"))
            }
        }
    }
    switch reply {
    case .json(let text): return text
    case .failed(let why): throw ScriptFailure(why: why)
    case .none: throw ScriptFailure(why: "no answer in \(webKitWait)")
    }
}

enum ScriptReply: Sendable { case json(String), failed(String), none }

/// Holds `scriptJSON`'s delivery on the main actor, so WebKit's completion can reach it.
@MainActor
final class ReplyBox {
    var deliver: ((ScriptReply) -> Void)?
}

struct ScriptFailure: Error, CustomStringConvertible {
    let why: String
    var description: String { why }
}

/// Pages for these tests; the rest come from `Pages`.
enum M4Pages {
    @Sendable static func route(_ request: TestServer.Request) -> TestServer.Response {
        switch request.path {
        case "/linked":
            return .html(Pages.page(title: "Linked", body: """
                <a id=link href='/b'><img id=pic src='/image.png' width=40 height=40></a>
                <a id=other href='/a'>A</a>
                <img id=lone src='/image.png' width=40 height=40>
                """))
        case "/framed-linked":
            return .html(Pages.page(title: "Framed Linked", body: """
                <p id=plain>Main text</p>
                <a href='/b'><img id=pic src='/image.png' width=40 height=40></a>
                <iframe src='/linked' width=300 height=200></iframe>
                """))
        case "/framed":
            return .html(Pages.page(title: "Framed", body: """
                <img id=lone src='/image.png' width=40 height=40>
                <iframe src='/b' width=200 height=100></iframe>
                """))
        case "/image.png":
            return .data(png, type: "image/png")
        case "/report.pdf":
            return .data(Pages.minimalPDF, type: "application/pdf",
                         headers: ["Content-Disposition": "attachment; filename=\"report.pdf\""])
        case "/media":
            return .html(Pages.page(title: "Media", body: "<audio id=a src='/tone.wav' loop></audio>"))
        case "/tone.wav":
            return .data(wav, type: "audio/wav")
        default:
            return Pages.route(request)
        }
    }

    /// Save Image shows only when the host app declares the Photos usage text (the simulator's
    /// test runner does).
    @MainActor static var imageItems: [LinkMenuItem] {
        WebViewPool.canSaveToPhotos ? [.saveImage, .copyImage] : [.copyImage]
    }

    /// A finger landing on `selector`, as far as the page can tell.
    static func press(_ selector: String) -> String {
        "document.querySelector('\(selector)').dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })); 0"
    }

    /// The same, on an element of the page's first (same-origin) iframe.
    static func pressInFrame(_ selector: String) -> String {
        """
        document.querySelector('iframe').contentDocument.querySelector('\(selector)')
          .dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })); 0
        """
    }

    static let png: Data = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
        UIColor.systemTeal.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }

    /// Two seconds of a quiet 440 Hz tone, 8 kHz mono 16-bit PCM.
    static let wav: Data = {
        let rate = 8_000
        let samples = (0..<(rate * 2)).map { index in
            Int16(sin(Double(index) * 2 * .pi * 440 / Double(rate)) * 1_000)
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count * 2))
        for sample in samples { append(sample) }
        return data
    }()
}
#endif
