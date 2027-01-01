#if canImport(UIKit)
import Foundation
import Testing
import UIKit
@testable import WebEngine

/// A tab's picture is only ever of the page the tab shows.
@MainActor
struct ThumbnailPageTests {
    private final class Snapshots {
        var answers: [(UIImage?) -> Void] = []
    }

    private static let picture = UIGraphicsImageRenderer(size: CGSize(width: 26, height: 40)).image {
        UIColor.red.setFill()
        $0.fill(CGRect(x: 0, y: 0, width: 26, height: 20))
    }

    /// A tab on `/a` with its picture stored. Snapshots are answered by the test from then on.
    private func picturedTab(_ harness: Harness) async throws -> (tab: Tab, snapshots: Snapshots) {
        let snapshots = Snapshots()
        harness.pool.thumbnails.takesSnapshot = { snapshots.answers.append($0) }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await load("/a", in: tab, harness)
        harness.pool.captureThumbnail(of: tab)
        try #require(snapshots.answers.count == 1)
        snapshots.answers.removeFirst()(Self.picture)
        try await waitUntil("the picture of A") { tab.thumbnailRevision == 1 }
        return (tab, snapshots)
    }

    private func load(_ path: String, in tab: Tab, _ harness: Harness) async throws {
        try await harness.load(path, in: tab)
        try await waitUntil("the ground is gone") { harness.pool.slot(for: tab)?.ground == nil }
    }

    @Test func aFailedCaptureLeavesNoPictureOfThePageBefore() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        try await load("/b", in: tab, harness)
        harness.pool.captureThumbnail(of: tab)
        snapshots.answers.removeFirst()(nil)
        #expect(await harness.pool.thumbnail(for: tab) == nil, "A's picture under B's address")
        #expect(tab.thumbnailRevision == 2, "the card is not told")
        await harness.pool.thumbnails.fileWorkSettled()
        #expect(!FileManager.default.fileExists(atPath: harness.pool.thumbnails.fileURL(for: tab.id).path))
    }

    /// A page with no size to draw is never asked for a snapshot.
    @Test func aCaptureThatCannotStartLeavesNoPictureOfThePageBefore() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        try await load("/b", in: tab, harness)
        try #require(harness.pool.existingWebView(for: tab)).frame = .zero
        harness.pool.captureThumbnail(of: tab)
        #expect(snapshots.answers.isEmpty)
        #expect(await harness.pool.thumbnail(for: tab) == nil, "A's picture under B's address")
    }

    @Test func aPictureOfAPageTheTabLeftMeanwhileIsNotStored() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        // WebKit answers only once the tab is on B, however long the load takes.
        harness.pool.thumbnails.replyTimeout = webKitWait
        harness.pool.captureThumbnail(of: tab)
        try await load("/b", in: tab, harness)
        #expect(tab.thumbnailRevision == 1)
        snapshots.answers.removeFirst()(Self.picture)
        try await waitUntil("the capture ended") { tab.thumbnailRevision == 2 }
        #expect(await harness.pool.thumbnail(for: tab) == nil, "A's picture under B's address")
    }

    @Test func aTabDiscardedBeforeTheAnswerGetsNoPictureOfThePageBefore() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        harness.pool.thumbnails.replyTimeout = webKitWait
        harness.pool.detach(tab)
        try #require(snapshots.answers.count == 1)
        try await harness.load("/b", in: tab)
        try await waitUntil("discarded") {
            harness.pool.handleMemoryWarning()
            return tab.tier == .discarded
        }
        snapshots.answers.removeFirst()(Self.picture)
        try await waitUntil("the capture ended") { tab.thumbnailRevision == 2 }
        #expect(await harness.pool.thumbnail(for: tab) == nil, "A's picture under B's address")
    }

    @Test func aTabClosedBeforeTheAnswerReopensWithNoPictureOfThePageBefore() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let (tab, _) = try await picturedTab(harness)
        await harness.pool.thumbnails.fileWorkSettled()
        try await load("/b", in: tab, harness)
        harness.pool.detach(tab)
        harness.pool.close(tab, keepingSavedState: true)
        await harness.pool.thumbnails.fileWorkSettled()
        let reopened = harness.pool.makeSavedTab(id: tab.id, url: harness.server.url("/b"), title: "B")
        #expect(await harness.pool.thumbnail(for: reopened) == nil, "A's picture under B's address")
    }

    /// The tab's card still names A, which the web view holds under the error page.
    @Test func aFailedLoadKeepsThePictureOfThePageUnderIt() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        tab.load(try #require(URL(string: "http://localhost:65530/nothing")))
        try await waitUntil("failed") { tab.loadError != nil && !tab.isLoading }
        #expect(tab.savedURL == harness.server.url("/a"))
        harness.pool.captureThumbnail(of: tab)
        snapshots.answers.removeFirst()(nil)
        #expect(tab.thumbnailRevision == 1)
        #expect(await harness.pool.thumbnail(for: tab) != nil)
    }

    /// The same document at an address it gave itself, then the same address loaded again.
    @Test func aFailedCaptureKeepsThePictureOfTheSamePage() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        tab.reload()
        try await waitUntil("reloaded") { tab.documentCount == 2 && !tab.isLoading }
        try await waitUntil("the ground is gone") { harness.pool.slot(for: tab)?.ground == nil }
        harness.pool.captureThumbnail(of: tab)
        snapshots.answers.removeFirst()(nil)
        #expect(tab.thumbnailRevision == 1)

        let moved = harness.server.url("/a?moved")
        _ = try await harness.evaluate("history.pushState({}, '', '/a?moved'); 0", in: tab)
        try await waitUntil("moved") { tab.url == moved }
        harness.pool.captureThumbnail(of: tab)
        snapshots.answers.removeFirst()(nil)
        #expect(tab.thumbnailRevision == 1, "the card flickers")
        #expect(await harness.pool.thumbnail(for: tab) != nil)
    }

    /// A split's page is pictured, then its pane widens and it leaves the screen before it is laid
    /// out again: the second capture gives way to the first.
    @Test func aCaptureOnItsWayOutlivesOneThatCannotStart() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        try await load("/b", in: tab, harness)
        harness.pool.captureThumbnail(of: tab)
        try #require(harness.pool.existingWebView(for: tab)).frame = .zero
        harness.pool.captureThumbnail(of: tab)
        #expect(tab.thumbnailRevision == 1)
        snapshots.answers.removeFirst()(Self.picture)
        try await waitUntil("the picture of B") { tab.thumbnailRevision == 2 }
        #expect(await harness.pool.thumbnail(for: tab) != nil)
    }

    /// The picture on disk is of the page the tab was saved on.
    @Test func aRestoredTabsPictureGoesWhenTheTabHasGoneOn() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let (tab, snapshots) = try await picturedTab(harness)
        await harness.pool.thumbnails.fileWorkSettled()
        harness.pool.close(tab, keepingSavedState: true)
        await harness.pool.saveAllTabs()
        let restored = harness.pool.makeSavedTab(id: tab.id, url: harness.server.url("/a"), title: "A")
        #expect(await harness.pool.thumbnail(for: restored) != nil)
        harness.pool.attach(restored, to: harness.container)
        try await harness.waitForLoad(of: harness.server.url("/a"), in: restored)
        try await waitUntil("the ground is gone") { harness.pool.slot(for: restored)?.ground == nil }
        harness.pool.captureThumbnail(of: restored)
        snapshots.answers.removeFirst()(nil)
        #expect(await harness.pool.thumbnail(for: restored) != nil, "still on its page")

        try await load("/b", in: restored, harness)
        harness.pool.captureThumbnail(of: restored)
        snapshots.answers.removeFirst()(nil)
        #expect(await harness.pool.thumbnail(for: restored) == nil, "A's picture under B's address")
    }
}
#endif
