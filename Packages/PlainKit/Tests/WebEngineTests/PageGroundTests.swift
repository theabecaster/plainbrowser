#if canImport(UIKit)
import DesignSystem
import Foundation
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

    /// Only what a script opened may be written into by its opener: no cover over that.
    @Test(arguments: [true, false])
    func aWindowAScriptOpenedHasNoGround(byLinkTap: Bool) async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let configuration = try #require(harness.pool.existingWebView(for: tab)).configuration
        let child = WKWebViewConfiguration()
        child.websiteDataStore = configuration.websiteDataStore
        _ = try #require(harness.pool.openChild(configuration: child, from: tab, byLinkTap: byLinkTap))
        let opened = try #require(harness.host.opened.last?.child)
        #expect((harness.pool.slot(for: opened)?.ground != nil) == byLinkTap)
    }

    private static func rgb(_ color: UIColor?) -> [Int] {
        var red = CGFloat(0), green = CGFloat(0), blue = CGFloat(0), alpha = CGFloat(0)
        color?.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue].map { Int(($0 * 255).rounded()) }
    }
}
#endif
