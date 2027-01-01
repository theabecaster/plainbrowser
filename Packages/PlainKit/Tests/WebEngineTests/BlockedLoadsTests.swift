#if canImport(UIKit)
import BrowserCore
import Foundation
import Synchronization
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// The page side is `UserScripts.blockedLoads` and the slot's judging. A page counts only while its
/// lists stay as they were when it committed.
@MainActor
@Suite(.serialized) struct BlockedLoadsTests {
    /// A real compiled list; a counting token while `counting`.
    final class CountingRules: UserContentRules {
        let list: WKContentRuleList
        let judge = RecordingJudge()
        var counting = true
        var generation = 1

        init(list: WKContentRuleList) { self.list = list }

        func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
            controller.removeAllContentRuleLists()
            controller.add(list)
        }

        func release(_ controller: WKUserContentController) {}
        func countingToken(for controller: WKUserContentController) -> Int? { counting ? generation : nil }
        var trackerJudge: (any TrackerJudging)? { judge }
    }

    /// Every load whose path says "tracker" is one.
    actor RecordingJudge: TrackerJudging {
        private(set) var asked: [BlockedLoad] = []

        func trackers(in loads: [BlockedLoad], pageHost: String, pageIsSecure: Bool) async -> [BlockedTracker] {
            asked += loads
            return loads.filter { $0.url.contains("tracker") }.map { _ in BlockedTracker(tracker: "tracker.test", host: pageHost) }
        }
    }

    nonisolated static let flips = Mutex(0)

    nonisolated static let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!

    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        switch path {
        case "/page":
            return .html("""
                <!doctype html><title>Page</title><body>
                <img src="/tracker.gif?a=1"><img src="/ok.gif"><script src="/tracker.js"></script>
                <script>addEventListener('pageshow', (e) => { if (e.persisted) window.restored = true; });</script>
                </body>
                """)
        // The page's own policy refuses another origin's image: an error, but not Plain's block.
        case "/csp":
            return .html("""
                <!doctype html><title>CSP</title><body>
                <img src="http://localhost:\(request.path.split(separator: "port=").last ?? "")/ok.gif">
                </body>
                """, headers: ["Content-Security-Policy": "img-src 'self'"])
        case "/plain": return .html("<!doctype html><title>Plain</title><body>nothing</body>")
        // Trackers the first time, none after.
        case "/flip":
            let first = flips.withLock { count in count += 1; return count == 1 }
            return .html(first
                ? "<!doctype html><title>Flip</title><body><img src='/tracker.gif?f=1'></body>"
                : "<!doctype html><title>Flip</title><body>no trackers now</body>")
        case "/ok.gif", "/tracker.gif": return .data(gif, type: "image/gif")
        case "/tracker.js": return .data(Data("window.ran = 1".utf8), type: "text/javascript")
        default: return .notFound
        }
    }

    func makeRules() async throws -> (CountingRules, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: "plain-bl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let store = try #require(WKContentRuleListStore(url: url))
        let list = try #require(try await store.compileContentRuleList(
            forIdentifier: "blocked-loads-test",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"tracker\\.gif"},"action":{"type":"block"}},{"trigger":{"url-filter":"tracker\\.js"},"action":{"type":"block"}}]"#
        ))
        return (CountingRules(list: list), url)
    }

    @Test func reportsBlockedLoadsOnlyAndStartsEmptyOnTheNextPage() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        var reported: [String] = []
        tab.onTrackersBlocked = { _, trackers, _ in reported += trackers }
        try await harness.load("/page", in: tab)
        try await waitUntil("trackers counted") { tab.blockedTrackers.count == 1 }
        let asked = await rules.judge.asked
        #expect(Set(asked.map { URL(string: $0.url)!.path() }) == ["/tracker.gif", "/tracker.js"])
        #expect(Set(asked.compactMap(\.resourceType)) == ["image", "script"])
        #expect(reported == ["tracker.test"])
        #expect(tab.blockedTrackers.pageHost == harness.server.url("/page").host())

        try await harness.load("/plain", in: tab)
        #expect(tab.blockedTrackers.count == 0)
        #expect(tab.blockedTrackers.pageHost == nil)
    }

    /// The page holds a batch for `blockedLoadBatchDelay`: a clear made meanwhile covers it only if
    /// its time is the loads' own. The load comes after the page's others, as a lazy picture's does.
    @Test func trackersCarryTheTimeTheirLoadsWereBlocked() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        var blocked: [Date] = []
        tab.onTrackersBlocked = { _, _, at in blocked.append(at) }
        try await harness.load("/plain", in: tab)
        let asked = try #require(try await harness.evaluate("""
            window.askedAt = Date.now();
            const image = new Image();
            image.onerror = () => { window.failedAt = Date.now(); };
            image.src = '/tracker.gif?late=1';
            document.body.append(image);
            window.askedAt
            """, in: tab) as? Double)
        try await waitUntil("trackers reported") { !blocked.isEmpty }
        let failed = try #require(try await harness.evaluate("window.failedAt", in: tab) as? Double)
        let at = try #require(blocked.first).timeIntervalSince1970 * 1000
        #expect(at >= asked - 1, "\(asked - at) ms before it was asked for")
        #expect(at <= failed + 1, "\(at - failed) ms after it failed")
    }

    @Test func thePagesClockCountsOnlyBetweenItsStartAndNow() {
        let start = Date(timeIntervalSince1970: 1_800_000_000), now = start.addingTimeInterval(60)
        func at(_ failed: TimeInterval) -> TimeInterval {
            WebViewPool.Slot.blockedAt(failedAt: start.addingTimeInterval(failed), documentStart: start, now: now).timeIntervalSince(start)
        }
        #expect(at(20) == 20)
        #expect(at(3600) == 60, "never after now")
        #expect(at(-3600) == 0, "never before the document")
    }

    /// It loads nothing again, so its script reports what it reported before.
    @Test func aPageBackFromTheCacheShowsItsCountAgain() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        var reported: [String] = []
        tab.onTrackersBlocked = { _, trackers, _ in reported += trackers }
        try await harness.load("/page", in: tab)
        try await waitUntil("trackers counted") { tab.blockedTrackers.count == 1 }
        try await harness.load("/plain", in: tab)
        #expect(tab.blockedTrackers.count == 0)

        tab.goBack()
        let page = harness.server.url("/page")
        try await harness.waitForLoad(of: page, in: tab)
        let restored = try await harness.evaluate("window.restored === true", in: tab) as? Bool
        #expect(restored == true, "the page came back from the back-forward cache")
        try await waitUntil("the count again") { tab.blockedTrackers.count == 1 }
        #expect(tab.blockedTrackers.pageHost == page.host())
        // The 30 days already have it.
        #expect(reported == ["tracker.test"])
    }

    /// The kept count was made under other lists.
    @Test func aPageBackFromTheCacheUnderOtherListsShowsNoCount() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        try await waitUntil("trackers counted") { tab.blockedTrackers.count == 1 }
        try await harness.load("/plain", in: tab)
        rules.generation += 1
        tab.goBack()
        try await harness.waitForLoad(of: harness.server.url("/page"), in: tab)
        let restored = try await harness.evaluate("window.restored === true", in: tab) as? Bool
        #expect(restored == true, "the page came back from the back-forward cache")
        try await Task.sleep(for: .milliseconds(800))
        #expect(tab.blockedTrackers.count == 0)
    }

    /// An entry reloaded with no trackers, left and returned to from the cache, shows none.
    @Test func aReloadedEntryKeepsNoOldCount() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        Self.flips.withLock { $0 = 0 }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/flip", in: tab)
        try await waitUntil("trackers counted") { tab.blockedTrackers.count == 1 }
        let flip = harness.server.url("/flip")
        tab.reload()
        try await waitUntil("reloaded") { tab.blockedTrackers.count == 0 }
        try await harness.waitForLoad(of: flip, in: tab)
        try await harness.load("/plain", in: tab)
        tab.goBack()
        try await harness.waitForLoad(of: flip, in: tab)
        try await Task.sleep(for: .milliseconds(800))
        #expect(tab.blockedTrackers.count == 0)
    }

    @Test func aLoadThePagesOwnPolicyRefusedIsNotReported() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/csp?port=\(harness.server.port)", in: tab)
        // Past the batch delay, with room for the message.
        try await Task.sleep(for: FixedChoices.blockedLoadBatchDelay + .milliseconds(700))
        #expect(await rules.judge.asked.isEmpty)
    }

    @Test func nothingCountsWithoutAToken() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        rules.counting = false
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        try await Task.sleep(for: FixedChoices.blockedLoadBatchDelay + .milliseconds(700))
        #expect(await rules.judge.asked.isEmpty)
        #expect(tab.blockedTrackers.count == 0)
    }

    /// Its loads may have gone out under other lists.
    @Test func aTokenChangedSinceTheCommitCountsNothing() async throws {
        let (rules, storeURL) = try await makeRules()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let harness = try await Harness(contentRules: rules, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        rules.generation += 1
        try await Task.sleep(for: FixedChoices.blockedLoadBatchDelay + .milliseconds(700))
        #expect(tab.blockedTrackers.count == 0)
    }
}
#endif
