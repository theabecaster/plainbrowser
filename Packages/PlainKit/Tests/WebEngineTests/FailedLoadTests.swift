#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Leaving a failed load's error page for the page under it (`Tab.leaveFailedLoad`, the blocked
/// page's Go Back): the content rules follow the page shown again, not the failed destination.
@MainActor
@Suite(.serialized) struct FailedLoadTests {
    /// Attaches one real list that blocks `/blocked-page` documents, and records every apply.
    final class BlockingRules: UserContentRules {
        let list: WKContentRuleList
        var applied: [URL?] = []

        init(list: WKContentRuleList) { self.list = list }

        func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
            applied.append(mainFrameURL)
            controller.removeAllContentRuleLists()
            controller.add(list)
        }

        func release(_ controller: WKUserContentController) {}
        func countingToken(for controller: WKUserContentController) -> Int? { nil }
        var trackerJudge: (any TrackerJudging)? { nil }
    }

    @Test func leavingABlockedLoadAppliesTheRulesOfThePageShownAgain() async throws {
        let storeURL = FileManager.default.temporaryDirectory.appending(path: "plain-fl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try #require(WKContentRuleListStore(url: storeURL))
        let list = try #require(try await store.compileContentRuleList(
            forIdentifier: "failed-load-test",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"blocked-page","resource-type":["document"]},"action":{"type":"block"}}]"#
        ))
        let rules = BlockingRules(list: list)
        let harness = try await Harness(contentRules: rules)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)

        let blocked = harness.server.url("/blocked-page")
        tab.load(blocked)
        try await waitUntil("the block") { tab.loadError != nil && !tab.isLoading }
        #expect(tab.loadError?.failure == .blockedByPlain)
        #expect(rules.applied.last == blocked)
        #expect(tab.pageUnderFailedLoad == harness.server.url("/a"))

        tab.leaveFailedLoad()
        #expect(tab.loadError == nil)
        #expect(tab.url == harness.server.url("/a"))
        #expect(rules.applied.last == harness.server.url("/a"))
    }

    /// W8: a link to a file becomes a download, so the page stays on screen: it gets its own
    /// content rules back, not the file's site's (set when the navigation started).
    @Test func aNavigationThatBecomesADownloadGivesThePageItsRulesBack() async throws {
        let rules = RecordingRules()
        let harness = try await Harness(contentRules: rules)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let file = harness.server.url("/raw")
        tab.load(file)
        try await waitUntil("the download") { !harness.host.endedDownloads.isEmpty }
        #expect(rules.applied.contains { $0.url == file }, "the rules were set for the file when it started")
        #expect(rules.applied.last?.url == harness.server.url("/a"), "the page shown gets its own rules back")
        #expect(tab.url == harness.server.url("/a"))
    }
}
#endif
