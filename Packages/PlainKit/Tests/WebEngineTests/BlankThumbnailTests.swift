#if canImport(UIKit)
import Testing
import UIKit
@testable import WebEngine

/// A snapshot of a page WebKit had not drawn yet is one flat color; it is no picture of the page
/// (`ThumbnailService.isFlat`, docs/research/tab-model-2026-11-30.md, F10).
@MainActor
struct BlankThumbnailTests {
    private func image(_ draw: (CGContext, CGRect) -> Void) -> UIImage {
        let size = CGSize(width: 260, height: 400)
        return UIGraphicsImageRenderer(size: size).image { draw($0.cgContext, CGRect(origin: .zero, size: size)) }
    }

    @Test func aFlatBackgroundIsBlank() async {
        for color in [UIColor.white, UIColor(red: 0.09, green: 0.21, blue: 0.31, alpha: 1), .black] {
            let flat = image { context, rect in
                color.setFill()
                context.fill(rect)
            }
            #expect(await ThumbnailService.isFlat(flat))
        }
    }

    @Test func aPageWithTextIsNotBlank() async {
        let page = image { context, rect in
            UIColor.white.setFill()
            context.fill(rect)
            UIColor.black.setFill()
            for row in 0..<20 { context.fill(CGRect(x: 20, y: 30 + row * 18, width: 180, height: 8)) }
        }
        #expect(await !ThumbnailService.isFlat(page))
    }

    /// A sparse page (one short line of body text on white) is still a picture.
    @Test func aSparsePageIsNotBlank() async {
        let page = image { context, rect in
            UIColor.white.setFill()
            context.fill(rect)
            let text = NSAttributedString(string: "A few words", attributes: [.font: UIFont.systemFont(ofSize: 17)])
            text.draw(at: CGPoint(x: 20, y: 40))
        }
        #expect(await !ThumbnailService.isFlat(page))
    }

    /// M4: a closed tab, kept for Reopen or not, leaves nothing in the service's bookkeeping, and
    /// a read of a tab with no picture leaves nothing either: no entry per closed tab for the
    /// whole session.
    @Test func closedTabsLeaveNoBookkeeping() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let thumbnails = harness.pool.thumbnails
        thumbnails.keepsFlatSnapshots = true
        var stored = 0
        thumbnails.onStored = { _, _, _ in stored += 1 }
        for (index, keep) in [false, true, false].enumerated() {
            let tab = try await harness.loadedTab("/a")
            let webView = try #require(harness.pool.existingWebView(for: tab))
            thumbnails.capture(webView, for: tab)
            try await waitUntil("stored") { stored == index + 1 }
            #expect(await thumbnails.thumbnail(for: tab.id) != nil)
            harness.pool.close(tab, keepingSavedState: keep)
        }
        for _ in 0..<3 { _ = await thumbnails.thumbnail(for: UUID()) }
        await thumbnails.fileWorkSettled()
        #expect(thumbnails.trackedTabs == 0)
    }
}
#endif
