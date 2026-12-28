#if canImport(UIKit)
import DesignSystem
import Foundation
import os
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// A tab's own ground covers its web view until its first page paints, and is gone after
/// (docs/decisions.md, "A tab shows its own ground until its page paints"). What it looks like on
/// screen is `PlainUITests/PageGroundTests`.
@Suite(.serialized) @MainActor
struct PageGroundTests {
    @Test(arguments: [true, false])
    func theGroundIsThereUntilTheFirstPagePaints(isPrivate: Bool) async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: isPrivate)
        harness.pool.attach(tab, to: harness.container)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(harness.pool.slot(for: tab)?.ground != nil)
        let cover = try #require(webView.subviews.last)
        #expect(cover.frame == webView.bounds)
        #expect(cover.isUserInteractionEnabled, "nothing under it can be tapped unseen")
        // Private is black in a light app too.
        #expect(cover.traitCollection.userInterfaceStyle == .dark || !isPrivate)
        let ground = isPrivate ? Palette.coal : Palette.background.resolvedColor(with: webView.traitCollection)
        #expect(Self.rgb(webView.underPageBackgroundColor) == Self.rgb(ground))

        try await harness.load("/a", in: tab)
        try await waitUntil("the ground is gone") { harness.pool.slot(for: tab)?.ground == nil }
        #expect(cover.superview == nil)
        #expect(webView.isOpaque)
        // The edges are the page's again: a page with no background is white.
        try await waitUntil("the page's own edges") { Self.rgb(webView.underPageBackgroundColor) == [255, 255, 255] }

        // Once in the web view's life: the next page replaces a page, not an empty document.
        try await harness.load("/b", in: tab)
        #expect(harness.pool.slot(for: tab)?.ground == nil)
    }

    /// A window a script opened has the ground too, until its opener writes into it: at once, or
    /// later, with or without an address on its way.
    @Test(arguments: ["", "/slow"], [true, false])
    func whatAnOpenerWritesShows(address: String, atOnce: Bool) async throws {
        let harness = try await Harness { request in
            request.path == "/slow" ? .html("", headers: ["X-Never-Answers": "1"]) : Pages.route(request)
        }
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let write = "window.child.document.write('<h1>Written</h1>');"
        _ = try await harness.evaluate("window.child = window.open('\(address)'); \(atOnce ? write : "") 0", in: tab)
        try await waitUntil("opened") { harness.host.opened.last?.child != nil }
        let child = try #require(harness.host.opened.last?.child)
        harness.pool.attach(child, to: harness.container)
        if !atOnce, !address.isEmpty {
            // Nothing is in it and its page is on its way: the ground stays.
            try await waitUntil("asked for") { harness.server.requests.contains { $0.path == "/slow" } }
            try await Self.drawFrames(in: child, harness)
            #expect(harness.pool.slot(for: child)?.ground != nil)
        }
        if !atOnce { _ = try await harness.evaluate("\(write) 0", in: tab) }
        try await waitUntil("the ground is gone") { harness.pool.slot(for: child)?.ground == nil }
        #expect(try await harness.evaluate("document.body.innerText", in: child) as? String == "Written")
    }

    /// The page's tree says nothing of a shadow root, and a title alone is nothing to see.
    @Test func onlyWhatCanBeSeenCountsAsWritten() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        _ = try await harness.evaluate("window.child = window.open(''); window.child.document.title = 'T'; 0", in: tab)
        let child = try #require(harness.host.opened.last?.child)
        harness.pool.attach(child, to: harness.container)
        try await Self.drawFrames(in: child, harness)
        #expect(harness.pool.slot(for: child)?.ground != nil)
        _ = try await harness.evaluate("""
            window.child.document.body.attachShadow({ mode: 'closed' }).innerHTML = '<h1>Shadow</h1>'; 0
            """, in: tab)
        try await waitUntil("the ground is gone") { harness.pool.slot(for: child)?.ground == nil }
    }

    /// The wait for an opener to write ends with its window, and does not hold the web view.
    @Test func aClosedWindowIsLetGo() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        _ = try await harness.evaluate("window.child = window.open(''); 0", in: tab)
        weak var ground: PageGround?
        do {
            let child = try #require(harness.host.opened.last?.child)
            harness.pool.attach(child, to: harness.container)
            ground = harness.pool.slot(for: child)?.ground
            #expect(ground != nil)
            // The ask is on its way in the page by then.
            try await Self.drawFrames(in: child, harness)
            harness.pool.close(child)
        }
        try await waitUntil("the ground is let go") { ground == nil }
    }

    /// A tab left before its page has painted has no picture, however the paper over it looks: its
    /// card draws the site. The page's own picture comes the next time the tab is left.
    @Test(arguments: [true, false])
    func aTabLeftUnderItsGroundHasNoPicture(isPrivate: Bool) async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = try await Harness { request in
            if request.path == "/a" { _ = gate.wait(timeout: .now() + 60) }
            return Pages.route(request)
        }
        defer {
            gate.signal()
            harness.cleanUp()
        }
        // The test window is never drawn, so every picture in it is one flat color: kept here, as
        // the paper's was where its grain showed.
        harness.pool.thumbnails.keepsFlatSnapshots = true
        let tab = harness.pool.makeTab(isPrivate: isPrivate)
        harness.pool.attach(tab, to: harness.container)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let url = harness.server.url("/a")
        tab.load(url)
        try await waitUntil("on its way") { webView.url == url }
        #expect(harness.pool.slot(for: tab)?.ground != nil)
        harness.pool.detach(tab)
        try await waitUntil("the card is told") { tab.thumbnailRevision == 1 }
        #expect(await harness.pool.thumbnail(for: tab) == nil, "a picture of the paper")

        // The page paints while the tab is away.
        gate.signal()
        try await harness.waitForLoad(of: url, in: tab)
        harness.pool.attach(tab, to: harness.container)
        try await waitUntil("the ground is gone") { harness.pool.slot(for: tab)?.ground == nil }
        harness.pool.detach(tab)
        try await waitUntil("the card is told again") { tab.thumbnailRevision == 2 }
        #expect(await harness.pool.thumbnail(for: tab) != nil, "no picture of the page")
    }

    /// The page on screen stays up while it loads again, and so does its card's picture.
    @Test func aTabLeftWhileItsPageReloadsKeepsAPicture() async throws {
        let answers = OSAllocatedUnfairLock(initialState: 0)
        let harness = try await Harness { request in
            guard request.path == "/a" else { return Pages.route(request) }
            let count = answers.withLock { $0 += 1; return $0 }
            return count == 1 ? Pages.route(request) : .html("", headers: ["X-Never-Answers": "1"])
        }
        defer { harness.cleanUp() }
        harness.pool.thumbnails.keepsFlatSnapshots = true
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await waitUntil("the ground is gone") { harness.pool.slot(for: tab)?.ground == nil }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        harness.pool.detach(tab)
        try await waitUntil("the picture") { tab.thumbnailRevision == 1 }
        #expect(await harness.pool.thumbnail(for: tab) != nil)

        harness.pool.attach(tab, to: harness.container)
        webView.reload()
        try await waitUntil("asked for again") { answers.withLock { $0 } == 2 }
        #expect(webView.isLoading)
        harness.pool.detach(tab)
        try await waitUntil("the card is told again") { tab.thumbnailRevision == 2 }
        #expect(await harness.pool.thumbnail(for: tab) != nil, "the picture is gone")
    }

    /// The window has had time for 30 frames: many times what the ground needs to go once it is told
    /// to. A window whose first load is on its way may get no frames: a short timer stands in.
    private static func drawFrames(in tab: Tab, _ harness: Harness) async throws {
        let webView = try #require(harness.pool.existingWebView(for: tab))
        _ = try await webView.callAsyncJavaScript(
            """
            let frames = 0;
            for (let i = 0; i < 30; i++) {
              await new Promise((next) => {
                requestAnimationFrame(() => { frames += 1; next(); });
                setTimeout(next, 50);
              });
            }
            return frames;
            """,
            contentWorld: .page
        )
    }

    private static func rgb(_ color: UIColor?) -> [Int] {
        var red = CGFloat(0), green = CGFloat(0), blue = CGFloat(0), alpha = CGFloat(0)
        color?.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue].map { Int(($0 * 255).rounded()) }
    }
}
#endif
