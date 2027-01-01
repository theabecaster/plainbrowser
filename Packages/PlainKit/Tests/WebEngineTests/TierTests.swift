#if canImport(UIKit)
import BrowserCore
import Darwin
import Foundation
import os
import Storage
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// With timings.
@Suite(.serialized) @MainActor
struct TierTests {
    @Test func leastRecentlyUsedTabsAreSuspendedThenDiscarded() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        var tabs: [Tab] = []
        for _ in 0..<10 {
            let tab = harness.pool.makeTab()
            harness.pool.attach(tab, to: harness.container)
            try await harness.load("/a", in: tab)
            harness.pool.detach(tab)
            tabs.append(tab)
        }
        let discardCount = 10 - EngineChoices.maxWebViews
        try await waitUntil("discards") { tabs.filter { $0.tier == .discarded }.count == discardCount }
        // Newest first: suspended (kept), then discarded.
        let tiers = tabs.reversed().map(\.tier)
        #expect(tiers == Array(repeating: .suspended, count: EngineChoices.maxWebViews)
            + Array(repeating: .discarded, count: discardCount))
        #expect(harness.pool.liveWebViewCount == EngineChoices.maxWebViews)
        for tab in tabs where tab.tier == .discarded {
            #expect(harness.pool.existingWebView(for: tab) == nil)
            #expect(tab.title == "A")
        }

        // Two visible tabs count toward the web view limit.
        let left = tabs[0], right = tabs[1]
        harness.pool.attach(left, to: harness.container)
        harness.pool.attach(right, to: harness.makePane(size: CGSize(width: 390, height: 780)))
        #expect(left.tier == .live && right.tier == .live)
        try await waitUntil("limit kept") { harness.pool.liveWebViewCount == EngineChoices.maxWebViews }
        harness.pool.handleMemoryWarning()
        try await waitUntil("hidden tabs discarded") { harness.pool.liveWebViewCount == 2 }
        #expect(left.tier == .live && right.tier == .live)
        #expect(harness.pool.existingWebView(for: left) != nil && harness.pool.existingWebView(for: right) != nil)
    }

    @Test func discardThenRestoreKeepsHistoryScrollAndSessionStorage() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let pool = WebViewPool(
            dataStore: .nonPersistent(), tabStates: states,
            thumbnailDirectory: harness.directory.appending(path: "T2")
        )
        pool.host = harness.host
        let tab = pool.makeTab()
        pool.attach(tab, to: harness.container)
        tab.load(harness.server.url("/a"))
        try await waitUntil("A") { tab.title == "A" && !tab.isLoading }
        tab.load(harness.server.url("/tall"))
        try await waitUntil("Tall") { tab.title == "Tall" && !tab.isLoading }
        let webView = try #require(pool.existingWebView(for: tab))
        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 600); sessionStorage.setItem('k', 'kept'); 0")
        try await waitUntil("scrolled") { webView.scrollView.contentOffset.y > 500 }
        // WebKit copies the scroll position into the history item a few hundred ms after scrolling
        // (not at 200 ms, always by 350 ms).
        try await Task.sleep(for: .milliseconds(500))

        pool.detach(tab)
        // A memory-warning discard skips the sessionStorage fetch; the last save (here the
        // resign-active flush) supplies it.
        await pool.saveAllTabs()
        let discardStart = ContinuousClock.now
        pool.handleMemoryWarning()
        try await waitUntil("discarded") { tab.tier == .discarded }
        let discardTime = ContinuousClock.now - discardStart
        #expect(pool.existingWebView(for: tab) == nil)
        let saved = try #require(tab.restoration)
        report("discard: \(String(format: "%.2f", ms(discardTime))) ms; interactionState \(saved.interactionState?.count ?? 0) B, sessionStorage \(saved.sessionStorage?.count ?? 0) B")
        #expect(saved.interactionState != nil)
        // The resign-active save already wrote a file, so wait for the discard's own write.
        try await waitUntil("state file holds the discard's state") {
            (try? Data(contentsOf: states.fileURL(for: tab.id))).flatMap { try? TabRestorationState(encoded: $0) } == saved
        }

        let restoreStart = ContinuousClock.now
        pool.attach(tab, to: harness.container)
        let attachTime = ContinuousClock.now - restoreStart
        let restored = try #require(pool.existingWebView(for: tab))
        try await waitUntil("restored page") { restored.url?.path() == "/tall" && !restored.isLoading }
        let restoreTime = ContinuousClock.now - restoreStart
        try? await waitUntil("scroll restored", timeout: .seconds(5)) { restored.scrollView.contentOffset.y > 500 }
        report("restored scroll offset: \(restored.scrollView.contentOffset.y)")
        #expect(restored.scrollView.contentOffset.y > 500)
        let scrollTime = ContinuousClock.now - restoreStart
        report(String(
            format: "restore discarded tab: attach call %.2f ms, page loaded %.2f ms, scroll back %.2f ms",
            ms(attachTime), ms(restoreTime), ms(scrollTime)
        ))
        #expect(tab.canGoBack)
        #expect(tab.tier == .live)
        let session = try await restored.evaluateJavaScript("sessionStorage.getItem('k')") as? String
        #expect(session == "kept")
        tab.goBack()
        try await waitUntil("back to A") { tab.title == "A" }
    }

    @Test func tabRestoredFromAPreviousLaunch() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let first = harness.pool.makeTab()
        harness.pool.attach(first, to: harness.container)
        try await harness.load("/a", in: first)
        try await harness.load("/b", in: first)
        let state = await first.restorationState()
        harness.pool.close(first)

        let reopened = harness.pool.makeTab(restoring: try TabRestorationState(encoded: state.encoded()))
        #expect(reopened.title == "B")
        #expect(reopened.tier == .discarded)
        harness.pool.attach(reopened, to: harness.container)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: reopened)
        #expect(reopened.canGoBack)

        // Back on a tab that is still discarded restores it first, then goes back.
        let another = harness.pool.makeTab(restoring: state)
        another.goBack()
        try await waitUntil("restored, then back") { another.title == "A" && !another.isLoading }
        #expect(another.canGoForward)
    }

    @Test func discardDuringARestoreKeepsTheSavedState() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let source = harness.pool.makeTab()
        harness.pool.attach(source, to: harness.container)
        try await harness.load("/a", in: source)
        try await harness.load("/b", in: source)
        _ = try await harness.evaluate("sessionStorage.setItem('k', 'v'); 0", in: source)
        let state = await source.restorationState()
        #expect(state.sessionStorage != nil)
        harness.pool.close(source)

        let tab = harness.pool.makeTab(restoring: state)
        tab.reload()  // starts the restore in a hidden web view; sessionStorage restores first
        harness.pool.handleMemoryWarning()
        try await waitUntil("discarded again") { tab.tier == .discarded }
        #expect(tab.restoration == state)
    }

    /// Suspended when off screen, never discarded. The attach time is printed, not bounded.
    @Test func attachingLiveTabsAgainAndAgainKeepsThemAlive() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let a = harness.pool.makeTab(), b = harness.pool.makeTab()
        for tab in [a, b] {
            harness.pool.attach(tab, to: harness.container)
            try await harness.load("/tall", in: tab)
            harness.pool.detach(tab)
        }
        var samples: [Duration] = []
        for round in 0..<20 {
            let tab = round.isMultiple(of: 2) ? a : b
            let start = ContinuousClock.now
            harness.pool.attach(tab, to: harness.container)
            samples.append(ContinuousClock.now - start)
            try await Task.sleep(for: .milliseconds(20))
            harness.pool.detach(tab)
        }
        report("attach live tab: \(describe(samples))")
        #expect(a.tier == .suspended && b.tier == .suspended)
    }

    @Test func thumbnailIsTakenWhenATabLeavesTheScreen() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        var timings: [(snapshot: Duration, write: Duration)] = []
        harness.pool.thumbnails.onStored = { _, snapshot, write in timings.append((snapshot, write)) }
        // The test window is never drawn on screen, so its snapshots are one flat color, which the
        // service drops as no picture; this measures the cost.
        harness.pool.thumbnails.keepsFlatSnapshots = true
        let tab = harness.pool.makeTab()
        for round in 0..<10 {
            harness.pool.attach(tab, to: harness.container)
            if round == 0 {
                try await harness.load("/tall", in: tab)
                // No picture is taken before the page has painted.
                try await waitUntil("the ground is gone") { harness.pool.slot(for: tab)?.ground == nil }
            }
            try await Task.sleep(for: .milliseconds(50))
            harness.pool.detach(tab)
            try await waitUntil("thumbnail \(round)") { timings.count == round + 1 }
        }
        report("thumbnail snapshot (main thread wait): \(describe(timings.map(\.snapshot)))")
        report("thumbnail encode+write (off main): \(describe(timings.map(\.write)))")
        #expect(tab.thumbnailRevision == 10)
        let image = try #require(await harness.pool.thumbnail(for: tab))
        report("thumbnail size \(image.size) @\(image.scale)x")
        let pixels = image.size.width * image.scale
        #expect(abs(pixels - FixedChoices.thumbnailWidth * EngineChoices.thumbnailPixelsPerPoint) < 2)

        // From disk after the memory cache is dropped.
        harness.pool.thumbnails.dropMemoryCache()
        let start = ContinuousClock.now
        let fromDisk = try #require(await harness.pool.thumbnail(for: tab))
        report(String(format: "thumbnail read+decode from disk: %.2f ms", ms(ContinuousClock.now - start)))
        #expect(fromDisk.size.width > 0)

        harness.pool.close(tab)
        try await waitUntil("file removed") {
            !FileManager.default.fileExists(atPath: harness.pool.thumbnails.fileURL(for: tab.id).path)
        }
    }

    // MARK: Crash recovery

    @Test func visibleTabReloadsAfterItsProcessIsKilled() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        _ = try await webView.evaluateJavaScript("window.marker = 1; 0")
        try kill(webView)
        try await waitUntil("reloaded") {
            harness.server.requests.filter { $0.path == "/a" }.count == 2 && !tab.isLoading
        }
        let marker = try await webView.evaluateJavaScript("window.marker === undefined")
        #expect(marker as? Bool == true)
        #expect(harness.host.keepsCrashing.isEmpty)
    }

    @Test func hiddenTabWhoseProcessIsKilledIsDiscardedThenRestored() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await harness.load("/b", in: tab)
        harness.pool.detach(tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        try kill(webView)
        // A kill of a suspended process is memory pressure, not a crash.
        try await waitUntil("discarded") { tab.tier == .discarded }
        #expect(harness.server.requests.filter { $0.path == "/b" }.count == 1)
        #expect(harness.host.keepsCrashing.isEmpty)
        harness.pool.attach(tab, to: harness.container)
        try await waitUntil("restored on attach") {
            harness.server.requests.filter { $0.path == "/b" }.count == 2 && !tab.isLoading && tab.title == "B"
        }
        #expect(tab.canGoBack)
    }

    @Test func tabsAreSavedAfterLoadingAndWhenTheAppLeaves() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let store = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await waitUntil("debounced save", timeout: .seconds(5)) {
            FileManager.default.fileExists(atPath: store.fileURL(for: tab.id).path)
        }
        let saved = try TabRestorationState(encoded: try #require(try await store.read(for: tab.id)))
        #expect(saved.url == harness.server.url("/a"))
        #expect(saved.interactionState != nil)

        let other = harness.pool.makeTab()
        try await harness.load("/b", in: other)
        _ = try await harness.evaluate("sessionStorage.setItem('k', 'v'); 0", in: tab)
        await harness.pool.saveAllTabs()
        let flushed = try TabRestorationState(encoded: try #require(try await store.read(for: other.id)))
        #expect(flushed.url == harness.server.url("/b"))
        let withSession = try TabRestorationState(encoded: try #require(try await store.read(for: tab.id)))
        #expect(withSession.sessionStorage != nil)
    }

    @Test func restoredFormResultAsksBeforeSendingTheFormAgain() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("form result") { tab.title == "B" && !tab.isLoading }
        let state = await tab.restorationState()
        #expect(state.isFormResult)
        harness.pool.close(tab)
        let posts = { harness.server.requests.filter { $0.method == "POST" }.count }
        #expect(posts() == 1)

        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("asked") { harness.host.resubmitAsks == 1 }
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        try await Task.sleep(for: .milliseconds(300))
        #expect(posts() == 1)
        #expect(restored.canGoBack)

        harness.host.resubmitAnswer = true
        let again = harness.pool.makeTab(restoring: state)
        harness.pool.attach(again, to: harness.container)
        let againView = try #require(harness.pool.existingWebView(for: again))
        // For a failure message.
        let served = { "posts \(posts()), asks \(harness.host.resubmitAsks), served \(harness.server.requests.map { "\($0.method) \($0.path)" })" }
        try await waitUntil("sent again (\(served()))") {
            posts() >= 2 && againView.url == harness.server.url("/b") && !againView.isLoading && again.title == "B"
        }
        // The declined tab's page process starts later than its answer, and WebKit can send the
        // form as the process comes up. A script brings the process up if nothing has yet; its load
        // is then either held back or sent.
        let restoredView = try #require(harness.pool.existingWebView(for: restored))
        _ = try await harness.evaluate("0", in: restored)
        try await waitUntil("declined tab's load decided (\(served()))") { restored.heldFormResends > 0 || posts() > 2 }
        try await waitUntil("declined tab settled (\(served()))") { !restoredView.isLoading }
        #expect(posts() == 2, "\(served())")
        #expect(restored.isAwaitingResubmit)

        // A tab just hidden counts as playing until WebKit answers, and is kept until then.
        harness.pool.detach(restored)
        try await waitUntil("declined tab discarded") {
            if restored.tier != .discarded { harness.pool.handleMemoryWarning() }
            return restored.tier == .discarded
        }
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("asked again") { harness.host.resubmitAsks == 3 }
        try await waitUntil("sent after Send (\(served()))") { posts() == 3 && !restored.isLoading && restored.title == "B" }
        #expect(!restored.isAwaitingResubmit)
    }

    private func posts(_ harness: Harness, to path: String? = nil) -> Int {
        harness.server.requests.filter { $0.method == "POST" && (path == nil || $0.path == path) }.count
    }

    /// Each is waited for until its result has committed. The server's count and the title can both
    /// read done first: every result is titled B, and the network process sends the post before the
    /// app hears that the load started.
    private func postForms(_ paths: [String], in tab: Tab, _ harness: Harness) async throws {
        let webView = try #require(harness.pool.existingWebView(for: tab))
        for (sent, path) in paths.enumerated() {
            _ = try await harness.evaluate(
                "var f = document.createElement('form'); f.method = 'post'; f.action = '\(path)'; document.body.appendChild(f); f.submit(); 0",
                in: tab
            )
            let result = harness.server.url(path)
            try await waitUntil("form result \(path)") {
                posts(harness) == sent + 1 && webView.backForwardList.currentItem?.url == result && !webView.isLoading && !tab.isLoading
            }
        }
    }

    /// One form post to /b, or posts to each of `paths` in turn (each a page titled B); the tab is
    /// closed.
    private func formResultState(_ harness: Harness, paths: [String] = []) async throws -> TabRestorationState {
        // A loaded machine can be slow to start a page's process, and past the deadline the user's
        // commands send nothing.
        harness.pool.heldPageSettleTimeout = .seconds(60)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        if paths.isEmpty {
            _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
            try await waitUntil("form result") { posts(harness) == 1 && tab.title == "B" && !tab.isLoading }
        }
        try await postForms(paths, in: tab, harness)
        let state = await tab.restorationState()
        #expect(state.isFormResult)
        harness.pool.close(tab)
        return state
    }

    @Test func reloadRightAfterDontSendSendsTheFormOnce() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = try await formResultState(harness)
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        let webView = try #require(harness.pool.existingWebView(for: restored))

        // The page's own load is held, the user's goes.
        restored.reload()
        try await waitUntil("sent on reload (posts \(posts(harness)))") {
            posts(harness) > 1 && !webView.isLoading && webView.url == harness.server.url("/b") && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(posts(harness) == 2)
        #expect(restored.heldFormResends == 1)
        #expect(restored.title == "B")
    }

    @Test func reloadWaitingBehindARestoreSendsTheFormWithoutAsking() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = try await formResultState(harness)

        // The user's Reload while the tab comes back is their answer.
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        let webView = try #require(harness.pool.existingWebView(for: restored))
        restored.reload()
        try await waitUntil("sent (posts \(posts(harness)))") {
            posts(harness) > 1 && !webView.isLoading && webView.url == harness.server.url("/b") && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(posts(harness) == 2)
        #expect(harness.host.resubmitAsks == 0)
    }

    @Test func backRightAfterDontSendSendsOnlyThePageGoneBackTo() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        // History /form, /b?first (sent), /b?second (sent).
        let state = try await formResultState(harness, paths: ["/b?first", "/b?second"])
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        let webView = try #require(harness.pool.existingWebView(for: restored))

        // The page before is sent again, the held one never.
        restored.goBack()
        try await waitUntil("back (\(harness.server.requests.map { "\($0.method) \($0.path)" }))") {
            webView.url == harness.server.url("/b?first") && !webView.isLoading && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(posts(harness, to: "/b?first") == 2)
        #expect(posts(harness, to: "/b?second") == 1)
    }

    @Test func backGivenWhileAskedWaitsForThePagesOwnLoad() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = try await formResultState(harness, paths: ["/b?first", "/b?second"])
        // Back waits behind the restore and the page's own load, so that load can't take its place.
        harness.host.whileResubmitAsks = { $0.goBack() }
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        let webView = try #require(harness.pool.existingWebView(for: restored))
        try await waitUntil("back (\(harness.server.requests.map { "\($0.method) \($0.path)" }))") {
            webView.url == harness.server.url("/b?first") && !webView.isLoading && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(harness.host.resubmitAsks == 1)
        #expect(restored.heldFormResends == 1)
        #expect(posts(harness, to: "/b?first") == 2)
        #expect(posts(harness, to: "/b?second") == 1)
    }

    @Test func reloadOfADiscardedHeldFormResultSendsItWithoutAsking() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = try await formResultState(harness)
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        let slot = try #require(harness.pool.slot(for: restored))
        try await waitUntil("held page settled") { !slot.settlesHeldPage }
        harness.pool.detach(restored)
        try await waitUntil("discarded") {
            if restored.tier != .discarded { harness.pool.handleMemoryWarning() }
            return restored.tier == .discarded
        }

        // The user's answer: no question, one send.
        restored.reload()
        try await waitUntil("sent (posts \(posts(harness)))") {
            posts(harness) == 2 && harness.pool.existingWebView(for: restored)?.isLoading == false && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(posts(harness) == 2)
        #expect(harness.host.resubmitAsks == 1)
    }

    @Test func unreadableHistoryOfAFormResultHoldsNoCommand() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = TabRestorationState(
            url: harness.server.url("/b"), title: "B", interactionState: Data("junk".utf8), sessionStorage: nil, isFormResult: true
        )
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        let slot = try #require(harness.pool.slot(for: restored))
        // No history came back, so no load of it is waited for.
        #expect(!slot.settlesHeldPage)
        #expect(slot.isReady)
        restored.load(harness.server.url("/a"))
        let webView = try #require(harness.pool.existingWebView(for: restored))
        try await waitUntil("loaded") { webView.url == harness.server.url("/a") && !webView.isLoading }
        #expect(posts(harness) == 0)
        #expect(!restored.isAwaitingResubmit)
    }

    @Test func forwardFromAHeldFormResultSendsOnlyThePageGoneForwardTo() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        harness.pool.heldPageSettleTimeout = .seconds(60)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        try await postForms(["/b?first", "/b?second"], in: tab, harness)
        // WebKit may send the first result again or show it from its cache.
        tab.goBack()
        try await waitUntil("back") { tab.url == harness.server.url("/b?first") && !tab.isLoading && tab.canGoForward }
        let first = posts(harness, to: "/b?first")
        let state = await tab.restorationState()
        harness.pool.close(tab)

        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        let webView = try #require(harness.pool.existingWebView(for: restored))
        restored.goForward()
        try await waitUntil("forward (\(harness.server.requests.map { "\($0.method) \($0.path)" }))") {
            webView.url == harness.server.url("/b?second") && !webView.isLoading && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(posts(harness, to: "/b?first") == first)
        #expect(posts(harness, to: "/b?second") == 2)
    }

    @Test func reloadOfASavedFormResultBeforeItIsReadSendsItWithoutAsking() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        harness.pool.heldPageSettleTimeout = .seconds(60)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("form result") { posts(harness) == 1 && tab.title == "B" && !tab.isLoading }
        let id = tab.id
        harness.pool.close(tab, keepingSavedState: true)
        try await waitUntil("state written on close") { FileManager.default.fileExists(atPath: states.fileURL(for: id).path) }

        // A saved tab knows only its address until its file is read.
        let saved = harness.pool.makeSavedTab(id: id, url: harness.server.url("/b"), title: "B")
        saved.reload()
        // A memory warning meanwhile keeps the tab for its Reload.
        harness.pool.handleMemoryWarning()
        #expect(harness.pool.existingWebView(for: saved) != nil)
        harness.pool.attach(saved, to: harness.container)
        let webView = try #require(harness.pool.existingWebView(for: saved))
        try await waitUntil("sent (posts \(posts(harness)))") {
            posts(harness) == 2 && !webView.isLoading && webView.url == harness.server.url("/b") && !saved.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: saved)
        #expect(posts(harness) == 2)
        #expect(harness.host.resubmitAsks == 0)
    }

    @Test func pullToRefreshOfASavedFormResultBeforeItIsReadSendsItWithoutAsking() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        harness.pool.heldPageSettleTimeout = .seconds(60)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("form result") { posts(harness) == 1 && tab.title == "B" && !tab.isLoading }
        let id = tab.id
        harness.pool.close(tab, keepingSavedState: true)
        try await waitUntil("state written on close") { FileManager.default.fileExists(atPath: states.fileURL(for: id).path) }

        let saved = harness.pool.makeSavedTab(id: id, url: harness.server.url("/b"), title: "B")
        harness.pool.attach(saved, to: harness.container)
        saved.reloadAtTop()
        let webView = try #require(harness.pool.existingWebView(for: saved))
        try await waitUntil("sent (posts \(posts(harness)))") {
            posts(harness) == 2 && !webView.isLoading && webView.url == harness.server.url("/b") && !saved.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: saved)
        #expect(posts(harness) == 2)
        #expect(harness.host.resubmitAsks == 0)
    }

    @Test func historyPickOnAHeldFormResultSendsThePagePicked() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = try await formResultState(harness, paths: ["/b?first", "/b?second"])
        let restored = harness.pool.makeTab(restoring: state)
        harness.pool.attach(restored, to: harness.container)
        try await waitUntil("awaiting resubmit") { restored.isAwaitingResubmit }
        let slot = try #require(harness.pool.slot(for: restored))
        try await waitUntil("held page settled") { !slot.settlesHeldPage }
        let webView = try #require(harness.pool.existingWebView(for: restored))

        // The pick's entry is no longer in the list.
        let gone = HistoryStep(title: "", url: harness.server.url("/b?first"), offset: -1, entry: ObjectIdentifier(NSObject()))
        restored.go(to: gone)
        #expect(slot.userFormLoads == 0)
        #expect(restored.isAwaitingResubmit)

        let step = try #require(restored.historySteps(forward: false).first)
        #expect(step.url == harness.server.url("/b?first"))
        restored.go(to: step)
        try await waitUntil("picked (\(harness.server.requests.map { "\($0.method) \($0.path)" }))") {
            webView.url == harness.server.url("/b?first") && !webView.isLoading && !restored.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: restored)
        #expect(posts(harness, to: "/b?first") == 2)
        #expect(posts(harness, to: "/b?second") == 1)
    }

    @Test func crashedFormResultWaitsForReloadBeforeSendingTheFormAgain() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("form result") { tab.title == "B" && !tab.isLoading }
        #expect(posts(harness) == 1)

        // The crash's reload would send the form again.
        let webView = try #require(harness.pool.existingWebView(for: tab))
        try kill(webView)
        try await waitUntil("waits after the crash (posts \(posts(harness)))") { tab.isAwaitingResubmit || posts(harness) > 1 }
        #expect(posts(harness) == 1)
        #expect(tab.isAwaitingResubmit)

        tab.reload()
        try await waitUntil("sent on reload (posts \(posts(harness)))") {
            posts(harness) == 2 && !webView.isLoading && webView.url == harness.server.url("/b") && !tab.isAwaitingResubmit
        }
        _ = try await harness.evaluate("0", in: tab)
        #expect(posts(harness) == 2)
        #expect(tab.heldFormResends == 0)
    }

    @Test func crashedFormResultHoldsWebKitsOwnReload() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("form result") { tab.title == "B" && !tab.isLoading }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        try kill(webView)
        try await waitUntil("waits after the crash") { tab.isAwaitingResubmit }

        // A reload that is not the user's is held.
        webView.reload()
        try await waitUntil("held (posts \(posts(harness)))") { tab.heldFormResends > 0 || posts(harness) > 1 }
        try await waitUntil("settled") { !webView.isLoading }
        _ = try await harness.evaluate("0", in: tab)
        #expect(posts(harness) == 1)
        #expect(tab.heldFormResends == 1)
        #expect(tab.isAwaitingResubmit)
    }

    @Test func unreadableHistoryFallsBackToTheSavedURL() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let state = TabRestorationState(
            url: harness.server.url("/b"), title: "B", interactionState: Data("junk".utf8), sessionStorage: nil
        )
        let tab = harness.pool.makeTab(restoring: state)
        harness.pool.attach(tab, to: harness.container)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
    }

    @Test func busyTabIsNeverDiscarded() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        _ = try await harness.evaluate("location.href = '/big.bin'; 0", in: tab)
        try await waitUntil("download start") { !harness.host.startedDownloads.isEmpty }
        harness.pool.detach(tab)
        harness.pool.handleMemoryWarning()
        try await Task.sleep(for: .milliseconds(300))
        #expect(tab.tier == .suspended)
        #expect(harness.pool.existingWebView(for: tab) != nil)
        harness.host.startedDownloads[0].cancel()
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        harness.pool.handleMemoryWarning()
        try await waitUntil("discarded once idle") { tab.tier == .discarded }
    }

    /// Requests are counted from 1; the others get page B.
    private func slowHarness(unanswered: ClosedRange<Int> = 1...1) async throws -> Harness {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        return try await Harness { request in
            guard request.path == "/slow" else { return Pages.route(request) }
            let number = asked.withLock { count in count += 1; return count }
            if unanswered.contains(number) { return .html("", headers: ["X-Never-Answers": "1"]) }
            return .html(Pages.page(title: "B", body: "<p>B</p>"))
        }
    }

    private func slowRequests(_ harness: Harness) -> [String] {
        harness.server.requests.filter { $0.path == "/slow" }.map(\.method)
    }

    /// Nothing committed, so WebKit's reload does nothing and Plain asks for the address again.
    @Test(arguments: [false, true])
    func aPageWhoseProcessDiesBeforeItBeginsIsAskedForAgain(isWarm: Bool) async throws {
        let harness = try await slowHarness()
        defer { harness.cleanUp() }
        if isWarm { harness.pool.warmUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        // The warm web view's own empty page is in before the tab asks for its first.
        try await waitUntil("warm") { harness.pool.slot(for: tab)?.warmUpNavigation == nil }
        let url = harness.server.url("/slow")
        tab.load(url)
        try await waitUntil("asked for") { slowRequests(harness).count == 1 }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(webView.backForwardList.currentItem == nil)
        try kill(webView)
        try await waitUntil("asked for again (tab at \(tab.url?.path() ?? "nil"), web view at \(webView.url?.path() ?? "nil"))") {
            slowRequests(harness).count == 2
        }
        try await harness.waitForLoad(of: url, in: tab)
        try await waitUntil("the title") { tab.title == "B" }
        #expect(tab.loadError == nil)
    }

    /// It keeps the way back.
    @Test func aRestoredTabWhoseProcessDiesBeforeItsPageBeginsComesBack() async throws {
        let harness = try await slowHarness(unanswered: 2...2)
        defer { harness.cleanUp() }
        let first = harness.pool.makeTab()
        harness.pool.attach(first, to: harness.container)
        try await harness.load("/a", in: first)
        try await harness.load("/slow", in: first)
        let state = await first.restorationState()
        harness.pool.close(first)

        let tab = harness.pool.makeTab(restoring: try TabRestorationState(encoded: state.encoded()))
        harness.pool.attach(tab, to: harness.container)
        try await waitUntil("asked for by the restore") { slowRequests(harness).count == 2 }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        try kill(webView)
        try await waitUntil("""
            asked for again (tab at \(tab.url?.path() ?? "nil"), web view at \(webView.url?.path() ?? "nil"), \
            item \(webView.backForwardList.currentItem?.url.path() ?? "nil"))
            """) { slowRequests(harness).count == 3 }
        try await harness.waitForLoad(of: harness.server.url("/slow"), in: tab)
        #expect(tab.title == "B")
        #expect(tab.canGoBack)
    }

    /// The shell is told once that it keeps crashing, and the person's Reload still loads it.
    @Test func aPageThatDiesEachTimeBeforeItBeginsStopsAtTheLimit() async throws {
        let harness = try await slowHarness(unanswered: 1...(EngineChoices.crashReloadLimit + 1))
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        tab.load(harness.server.url("/slow"))
        let webView = try #require(harness.pool.existingWebView(for: tab))
        for asked in 1...(EngineChoices.crashReloadLimit + 1) {
            try await waitUntil("asked for \(asked) times (\(slowRequests(harness).count))") { slowRequests(harness).count == asked }
            #expect(harness.host.keepsCrashing.isEmpty)
            try kill(webView)
        }
        try await waitUntil("told that it keeps crashing") { !harness.host.keepsCrashing.isEmpty }
        // The next request is the person's own Reload.
        #expect(!webView.isLoading)
        #expect(slowRequests(harness).count == EngineChoices.crashReloadLimit + 1)
        tab.reload()
        try await harness.waitForLoad(of: harness.server.url("/slow"), in: tab)
        #expect(tab.title == "B")
        #expect(slowRequests(harness).count == EngineChoices.crashReloadLimit + 2)
        #expect(harness.host.keepsCrashing.count == 1)
    }

    /// Nor is its address asked for without it: the tab waits for the user's reload.
    @Test func aFormWhoseProcessDiesBeforeItsAnswerWaitsForTheUser() async throws {
        let harness = try await slowHarness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        var request = URLRequest(url: harness.server.url("/slow"))
        request.httpMethod = "POST"
        webView.load(request)
        try await waitUntil("sent") { slowRequests(harness).count == 1 }
        try kill(webView)
        try await waitUntil("waits for the user (asked \(slowRequests(harness)))") {
            tab.isAwaitingResubmit || slowRequests(harness).count > 1
        }
        #expect(slowRequests(harness) == ["POST"])
        #expect(tab.isAwaitingResubmit)

        // Saved and restored, it still waits.
        let state = await tab.restorationState()
        #expect(state.isFormResult)

        // The user's Reload: what was sent is gone with the process, so the address is loaded.
        tab.reload()
        try await harness.waitForLoad(of: harness.server.url("/slow"), in: tab)
        #expect(slowRequests(harness) == ["POST", "GET"])
        #expect(!tab.isAwaitingResubmit)
        #expect(!tab.isFormResult)
    }

    /// A tab with no page has no address again, a tab with a page is back on it.
    @Test(arguments: [false, true])
    func aStopBeforeThePageBeginsIsKept(hasPage: Bool) async throws {
        let harness = try await slowHarness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        if hasPage { try await harness.load("/a", in: tab) }
        tab.load(harness.server.url("/slow"))
        try await waitUntil("asked for") { slowRequests(harness).count == 1 }
        tab.stopLoading()
        let shown = hasPage ? harness.server.url("/a") : nil
        try await waitUntil("back (tab at \(tab.url?.path() ?? "nil"))") { tab.url == shown && !tab.isLoading }
        #expect(tab.loadError == nil)
        try await harness.load("/b", in: tab)
        #expect(slowRequests(harness).count == 1)
    }

    @Test func crashLoopStopsAutomaticReloads() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        for _ in 0...EngineChoices.crashReloadLimit {
            harness.pool.webContentProcessDidTerminate(tab)
        }
        #expect(harness.host.keepsCrashing.count == 1)
    }

    /// Test only: reads WebKit's private process id.
    private func kill(_ webView: WKWebView) throws {
        let pid = try #require(webView.value(forKey: "_webProcessIdentifier") as? Int32)
        // Never 0: that is this process's own group.
        try #require(pid > 0)
        #expect(Darwin.kill(pid, SIGKILL) == 0)
    }
}
#endif
