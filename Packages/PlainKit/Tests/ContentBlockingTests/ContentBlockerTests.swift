// WebKit content-rule tests. They compile the real bundled lists, so they run on an iOS simulator
// only (`xcodebuild test -scheme PlainKit-Package -destination ...`); `swift test` on macOS skips
// them to stay fast.
#if os(iOS)
import BrowserCore
@testable import ContentBlocking
import CryptoKit
import Foundation
import Testing
import WebKit

@MainActor
@Suite(.serialized) struct ContentBlockerTests {
    /// Cold compile of every bundled list into an empty store, then a warm launch: a new store
    /// object and a new blocker on the same folder, which must find every list without compiling.
    @Test func compilesOnceThenLooksUp() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }

        // An old version of a bundled list and a list some other code owns.
        let tiny = #"[{"trigger":{"url-filter":"x"},"action":{"type":"block"}}]"#
        _ = try await store.compileContentRuleList(
            forIdentifier: "blocklist-01-0000000000000000", encodedContentRuleList: tiny)
        _ = try await store.compileContentRuleList(forIdentifier: "other-list", encodedContentRuleList: tiny)

        let cold = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store)
        let coldReport = await cold.prepare()
        #expect(coldReport.failures.isEmpty, "\(coldReport.failures)")
        #expect(!coldReport.lists.isEmpty)
        #expect(coldReport.lists.allSatisfy { $0.compiled })
        #expect(cold.ruleLists.count == coldReport.lists.count)
        #expect(coldReport.removedStale == ["blocklist-01-0000000000000000"])
        let remaining = await store.availableIdentifiers() ?? []
        #expect(remaining.contains("other-list"))
        #expect(Set(remaining.filter { $0.hasPrefix("blocklist-") }) == Set(coldReport.lists.map(\.identifier)))

        let warm = ContentBlocker(allowListStore: MemoryAllowListStore(), store: WKContentRuleListStore(url: url))
        let warmReport = await warm.prepare()
        #expect(warmReport.failures.isEmpty, "\(warmReport.failures)")
        #expect(warmReport.lists.count == coldReport.lists.count)
        #expect(warmReport.lists.allSatisfy { !$0.compiled })

        log("cold compile", coldReport)
        log("warm lookup", warmReport)
    }

    /// The Privacy Report counts only while every bundled blocking list is attached: never on a
    /// site with blocking off, and a new token once what is attached changes.
    @Test func countingTokenFollowsTheAttachedLists() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store)
        let controller = WKUserContentController()
        blocker.apply(to: controller, forMainFrameURL: PageProbe.url(host: "news.example"))
        #expect(blocker.countingToken(for: controller) == nil, "nothing compiled yet")
        await blocker.prepare()
        let token = try #require(blocker.countingToken(for: controller))
        #expect(blocker.countingToken(for: WKUserContentController()) == nil, "a controller it doesn't manage")

        blocker.setBlockingEnabled(false, forHost: "news.example")
        #expect(blocker.countingToken(for: controller) == nil, "blocking off for the site")
        blocker.setBlockingEnabled(true, forHost: "news.example")
        let again = try #require(blocker.countingToken(for: controller))
        #expect(again != token, "the lists were detached and attached again")

        // The judge knows a bundled tracker.
        let found = await blocker.trackerJudge?.trackers(
            in: [BlockedLoad(url: "https://www.googletagmanager.com/gtm.js?id=GTM-X", resourceType: "script")],
            pageHost: "news.example", pageIsSecure: true
        )
        #expect(found?.map(\.tracker) == ["googletagmanager.com"])
    }

    @Test func blocksAdsAndHonorsTheAllowList() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = MemoryAllowListStore()
        let blocker = ContentBlocker(allowListStore: allowList, store: store)
        await blocker.prepare()
        let probe = PageProbe()

        // Blocked: the ad image never reaches the network layer, and the ad element is hidden.
        let newsURL = PageProbe.url(host: "news.example")
        let newsController = WKUserContentController()
        blocker.apply(to: newsController, forMainFrameURL: newsURL)
        let newsView = WKWebView(frame: .zero, configuration: probe.configuration(controller: newsController))
        let blocked = try await probe.load(newsURL, in: newsView)
        #expect(blocked == .init(adLoaded: false, ownImageLoaded: true, adElementHidden: true))
        #expect(!probe.requestedURLs.contains { $0.host == "ad.doubleclick.net" })

        // "Turn off on this site", then reload: everything loads.
        #expect(blocker.isBlockingEnabled(for: newsURL))
        blocker.setBlockingEnabled(false, forHost: "www.news.example")
        #expect(!blocker.isBlockingEnabled(for: newsURL))
        let allowed = try await probe.load(newsURL, in: newsView)
        #expect(allowed == .init(adLoaded: true, ownImageLoaded: true, adElementHidden: false))
        #expect(probe.requestedURLs.contains { $0.host == "ad.doubleclick.net" })

        // Another site in another tab is still blocked.
        let otherURL = PageProbe.url(host: "other.example")
        let otherController = WKUserContentController()
        blocker.apply(to: otherController, forMainFrameURL: otherURL)
        let otherView = WKWebView(frame: .zero, configuration: probe.configuration(controller: otherController))
        #expect(try await probe.load(otherURL, in: otherView).adLoaded == false)

        // The same tab navigating away from the allowed site gets blocking back.
        blocker.apply(to: newsController, forMainFrameURL: otherURL)
        #expect(try await probe.load(otherURL, in: newsView).adLoaded == false)

        // The choice was saved, and a new blocker (next launch) reads it back.
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["news.example"])
        let relaunched = ContentBlocker(allowListStore: allowList, store: store)
        await relaunched.prepare()
        #expect(!relaunched.isBlockingEnabled(for: newsURL))

        // Turning it back on removes the entry.
        relaunched.setBlockingEnabled(true, forHost: "news.example")
        await relaunched.waitForPendingSaves()
        #expect(await allowList.sites.isEmpty)
    }

    /// Lists finishing after a controller registered are attached to it then.
    @Test func attachesListsThatFinishLater() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store)
        let probe = PageProbe()
        let pageURL = PageProbe.url(host: "early.example")
        let controller = WKUserContentController()
        blocker.apply(to: controller, forMainFrameURL: pageURL)
        #expect(blocker.ruleLists.isEmpty)

        await blocker.prepare()
        let webView = WKWebView(frame: .zero, configuration: probe.configuration(controller: controller))
        #expect(try await probe.load(pageURL, in: webView).adLoaded == false)

        // Edits made before the stored allow-list loads are kept on top of it.
        let allowList = MemoryAllowListStore(["kept.example"])
        let early = ContentBlocker(allowListStore: allowList, store: store)
        early.setBlockingEnabled(false, forHost: "early.example")
        await early.prepare()
        await early.waitForPendingSaves()
        #expect(await allowList.sites == ["kept.example", "early.example"])
    }

    /// An edit made before anything loaded is saved by `waitForPendingSaves()` alone.
    @Test func savesEditsMadeBeforePrepare() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = MemoryAllowListStore(["kept.example"])
        let blocker = ContentBlocker(allowListStore: allowList, store: store)
        blocker.setBlockingEnabled(false, forHost: "new.example")
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["kept.example", "new.example"])
        #expect(!blocker.isBlockingEnabled(for: URL(string: "https://kept.example/")))
    }

    /// A list whose file does not match the manifest's hash is skipped, not compiled.
    @Test func rejectsAListWithAWrongHash() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let resources = url.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let json = #"[{"trigger":{"url-filter":"ads"},"action":{"type":"block"}}]"#
        try Data(json.utf8).write(to: resources.appendingPathComponent("blocklist-01.json"))
        let manifest = RuleListManifest(lists: [
            .init(name: "blocklist-01", file: "blocklist-01.json", sha256: String(repeating: "0", count: 64), ruleCount: 1),
        ])
        try JSONEncoder().encode(manifest).write(to: resources.appendingPathComponent("manifest.json"))

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: resources)
        let report = await blocker.prepare()
        #expect(report.lists.isEmpty)
        #expect(report.failures.count == 1)
        #expect(blocker.ruleLists.isEmpty)
        #expect(blocker.isReady)
    }

    /// An app update changed the lists: until the new ones compile, the previously compiled list
    /// stays attached, so the page is still blocked; then it is swapped out and deleted.
    @Test func previousListsStayAttachedWhileNewOnesCompile() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let old = "blocklist-01-f2-0000000000000000"
        let oldRules = #"[{"trigger":{"url-filter":"doubleclick"},"action":{"type":"block"}}]"#
        _ = try await store.compileContentRuleList(forIdentifier: old, encodedContentRuleList: oldRules)

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store)
        let probe = PageProbe()
        let pageURL = PageProbe.url(host: "update.example")
        let controller = WKUserContentController()
        blocker.apply(to: controller, forMainFrameURL: pageURL)
        let webView = WKWebView(frame: .zero, configuration: probe.configuration(controller: controller))

        let preparing = Task { await blocker.prepare() }
        while !blocker.ruleLists.contains(where: { $0.identifier == old }) && !blocker.isReady { await Task.yield() }
        #expect(!blocker.isReady, "the bundled lists compiled before the stand-in could be seen")
        // Mid-update: the old list blocks the ad.
        #expect(try await probe.load(pageURL, in: webView).adLoaded == false)

        let report = await preparing.value
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.standIns == [old])
        #expect(report.removedStale == [old])
        #expect(!blocker.ruleLists.contains { $0.identifier == old })
        #expect(blocker.ruleLists.first?.identifier?.hasPrefix(FixedChoices.priorityBlocklist + "-") == true)
        #expect(try await probe.load(pageURL, in: webView).adLoaded == false)
    }

    /// A new list that fails to compile is off until the next launch retries: the old lists stand
    /// in only while the compiles run (an old list can carry rules a fix took out, such as the
    /// pre-2026-12-05 lists that blocked the page the user opened), and wait in the store.
    @Test func standInsGoWhenACompileFails() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let old = "blocklist-01-f2-0000000000000000"
        _ = try await store.compileContentRuleList(
            forIdentifier: old, encodedContentRuleList: #"[{"trigger":{"url-filter":"ads"},"action":{"type":"block"}}]"#)
        let resources = url.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: resources.appendingPathComponent("blocklist-01.json"))
        let manifest = RuleListManifest(lists: [
            .init(name: "blocklist-01", file: "blocklist-01.json", sha256: String(repeating: "1", count: 64), ruleCount: 1),
        ])
        try JSONEncoder().encode(manifest).write(to: resources.appendingPathComponent("manifest.json"))

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: resources)
        let report = await blocker.prepare()
        #expect(report.failures.count == 1)
        #expect(report.removedStale.isEmpty)
        #expect(blocker.ruleLists.isEmpty)
        #expect(await store.availableIdentifiers()?.contains(old) == true)
    }

    /// Stand-ins keep their kind, from their names: an old pages list leaves an Open Anyway site
    /// while the new lists compile, as the new one does.
    @Test func standInsKeepTheirKind() async throws {
        #expect(RuleListManifest.Kind(inferredFrom: "blocklist-pages-f2-0123456789abcdef") == .pages)
        #expect(RuleListManifest.Kind(inferredFrom: "blocklist-cookies-01-f2-0123456789abcdef") == .cookieBanners)
        #expect(RuleListManifest.Kind(inferredFrom: "blocklist-03-f2-0123456789abcdef") == .blocking)
        #expect(RuleListManifest.isCurrentFormat("blocklist-cookies-01-f2-0123456789abcdef"))
        #expect(!RuleListManifest.isCurrentFormat("blocklist-06-0123456789abcdef"))
        #expect(!RuleListManifest.isCurrentFormat("blocklist-pages-0123456789abcdef"))

        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let old = "blocklist-pages-f2-0000000000000000"
        _ = try await store.compileContentRuleList(
            forIdentifier: old,
            encodedContentRuleList: #"[{"trigger":{"url-filter":"blocked-page","resource-type":["document"]},"action":{"type":"block"}}]"#)
        let resources = url.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: resources.appendingPathComponent("blocklist-pages.json"))
        let hash = SHA256.hash(data: Data("not json".utf8)).map { String(format: "%02x", $0) }.joined()
        let manifest = RuleListManifest(lists: [
            .init(name: "blocklist-pages", file: "blocklist-pages.json", sha256: hash, ruleCount: 1, kind: .pages),
        ])
        try JSONEncoder().encode(manifest).write(to: resources.appendingPathComponent("manifest.json"))

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: resources)
        let opened = URL(string: "https://www.opened.example/blocked-page")!
        blocker.openPageAnyway(host: "opened.example")
        let openedController = WKUserContentController()
        let otherController = WKUserContentController()
        blocker.apply(to: openedController, forMainFrameURL: opened)
        blocker.apply(to: otherController, forMainFrameURL: URL(string: "https://other.example/")!)
        let preparing = Task { await blocker.prepare() }
        while !blocker.ruleLists.contains(where: { $0.identifier == old }) && !blocker.isReady { await Task.yield() }
        #expect(!blocker.isReady, "the compile ended before the stand-in could be seen")
        // Mid-update: the old pages list stands in on other sites only.
        #expect(blocker.attachedIdentifiers(for: openedController).isEmpty)
        #expect(blocker.attachedIdentifiers(for: otherController) == [old])

        let report = await preparing.value
        #expect(report.failures.count == 1)
        // The compile failed: the old list is off everywhere, not kept.
        #expect(blocker.ruleLists.isEmpty)
        #expect(blocker.attachedIdentifiers(for: otherController).isEmpty)
    }

    /// Lists compiled from an older manifest format never stand in, not even mid-update, and go
    /// from the store once the new lists are in: an old list could block the page the user
    /// opened, and its kind is unknown (the old cookie list `blocklist-06` would follow Content
    /// Blocking instead of Cookie Banner Blocking).
    @Test func oldFormatListsNeverStandIn() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        let legacy = ["blocklist-01-0000000000000000", "blocklist-06-0000000000000000"]
        for identifier in legacy {
            _ = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules)
        }
        let resources = url.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let json = #"[{"trigger":{"url-filter":"doubleclick"},"action":{"type":"block"}}]"#
        try Data(json.utf8).write(to: resources.appendingPathComponent("blocklist-01.json"))
        let hash = SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
        try JSONEncoder().encode(RuleListManifest(lists: [
            .init(name: "blocklist-01", file: "blocklist-01.json", sha256: hash, ruleCount: 1),
        ])).write(to: resources.appendingPathComponent("manifest.json"))

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: resources)
        let cookiesOff = WKUserContentController()
        let regular = WKUserContentController()
        let page = URL(string: "https://legacy.example/")!
        blocker.apply(to: cookiesOff, forMainFrameURL: page, isPrivate: false, cookieBannersOff: true)
        blocker.apply(to: regular, forMainFrameURL: page)
        let preparing = Task { await blocker.prepare() }
        var sawLegacy = false
        while !blocker.isReady {
            let attached = blocker.attachedIdentifiers(for: cookiesOff) + blocker.attachedIdentifiers(for: regular)
                + blocker.ruleLists.compactMap(\.identifier)
            if attached.contains(where: legacy.contains) { sawLegacy = true }
            await Task.yield()
        }
        let report = await preparing.value
        #expect(!sawLegacy)
        #expect(report.standIns.isEmpty)
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(blocker.attachedIdentifiers(for: regular) == ["blocklist-01-f2-\(hash.prefix(16))"])
        #expect(Set(report.removedStale) == Set(legacy))
        let remaining = await store.availableIdentifiers() ?? []
        #expect(!remaining.contains(where: legacy.contains))
    }

    /// A private tab's choice holds for the private session only: it never reaches the store, it
    /// leaves regular tabs alone, a site it has not decided follows the regular choice, and it
    /// goes with the session.
    @Test func privateChoicesAreNotSaved() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = MemoryAllowListStore(["regular.example"])
        let blocker = ContentBlocker(allowListStore: allowList, store: store)
        await blocker.prepare()
        let probe = PageProbe()
        let pageURL = PageProbe.url(host: "private.example")
        let regularOff = PageProbe.url(host: "regular.example")

        blocker.setBlockingEnabled(false, forHost: "private.example", isPrivate: true)
        #expect(!blocker.isBlockingEnabled(for: pageURL, isPrivate: true))
        #expect(blocker.isBlockingEnabled(for: pageURL), "regular tabs keep blocking")
        #expect(!blocker.isBlockingEnabled(for: regularOff, isPrivate: true), "the regular choice shows through")

        // A private tab's page loads unblocked; a regular tab's page on the same site stays blocked.
        let privateController = WKUserContentController()
        blocker.apply(to: privateController, forMainFrameURL: pageURL, isPrivate: true, cookieBannersOff: false)
        let privateView = WKWebView(frame: .zero, configuration: probe.configuration(controller: privateController))
        #expect(try await probe.load(pageURL, in: privateView).adLoaded == true)
        let regularController = WKUserContentController()
        blocker.apply(to: regularController, forMainFrameURL: pageURL, isPrivate: false, cookieBannersOff: false)
        let regularView = WKWebView(frame: .zero, configuration: probe.configuration(controller: regularController))
        #expect(try await probe.load(pageURL, in: regularView).adLoaded == false)

        // A private tab turning a regularly-off site back on, also for this session only.
        blocker.setBlockingEnabled(true, forHost: "regular.example", isPrivate: true)
        #expect(blocker.isBlockingEnabled(for: regularOff, isPrivate: true))
        #expect(!blocker.isBlockingEnabled(for: regularOff))

        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["regular.example"])
        #expect(await allowList.saveCount == 0, "a private choice is never saved")

        // A regular change still reaches private tabs where they made no choice of their own.
        blocker.setBlockingEnabled(false, forHost: "later.example")
        #expect(!blocker.isBlockingEnabled(for: PageProbe.url(host: "later.example"), isPrivate: true))

        blocker.endPrivateSession()
        #expect(blocker.isBlockingEnabled(for: pageURL, isPrivate: true))
        #expect(!blocker.isBlockingEnabled(for: regularOff, isPrivate: true))
        #expect(try await probe.load(pageURL, in: privateView).adLoaded == false, "detached lists come back")
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["regular.example", "later.example"])
    }

    /// The cookie lists are their own compiled lists: they stay out where Cookie Banner Blocking
    /// is off, while ad blocking stays, and they stay in where only Content Blocking is off.
    @Test func cookieListsFollowCookieBannerBlocking() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let resources = url.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        func write(_ name: String, _ json: String, kind: RuleListManifest.Kind) throws -> RuleListManifest.List {
            let data = Data(json.utf8)
            try data.write(to: resources.appendingPathComponent("\(name).json"))
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return .init(name: name, file: "\(name).json", sha256: hash, ruleCount: 1, kind: kind)
        }
        let lists = [
            try write("blocklist-01", #"[{"trigger":{"url-filter":"doubleclick"},"action":{"type":"block"}}]"#, kind: .blocking),
            try write(
                "blocklist-02", ##"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":"#ad_banner"}}]"##,
                kind: .cookieBanners),
        ]
        try JSONEncoder().encode(RuleListManifest(lists: lists)).write(to: resources.appendingPathComponent("manifest.json"))
        let decoded = try await RuleListManifest.load(from: resources)
        #expect(decoded.lists.map(\.kind) == [.blocking, .cookieBanners])

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: resources)
        let report = await blocker.prepare()
        #expect(report.failures.isEmpty, "\(report.failures)")
        let probe = PageProbe()
        let pageURL = PageProbe.url(host: "cookies.example")
        let controller = WKUserContentController()
        let webView = WKWebView(frame: .zero, configuration: probe.configuration(controller: controller))

        blocker.apply(to: controller, forMainFrameURL: pageURL, isPrivate: false, cookieBannersOff: false)
        #expect(try await probe.load(pageURL, in: webView) == .init(adLoaded: false, ownImageLoaded: true, adElementHidden: true))

        blocker.apply(to: controller, forMainFrameURL: pageURL, isPrivate: false, cookieBannersOff: true)
        #expect(try await probe.load(pageURL, in: webView) == .init(adLoaded: false, ownImageLoaded: true, adElementHidden: false))

        blocker.setBlockingEnabled(false, forHost: "cookies.example")
        blocker.apply(to: controller, forMainFrameURL: pageURL, isPrivate: false, cookieBannersOff: false)
        #expect(try await probe.load(pageURL, in: webView) == .init(adLoaded: true, ownImageLoaded: true, adElementHidden: true))

        // Clear History and Data: both kinds of list come back to the page at once, before any
        // navigation applies the rules again.
        blocker.apply(to: controller, forMainFrameURL: pageURL, isPrivate: true, cookieBannersOff: true)
        blocker.removeAllSiteChoices()
        #expect(try await probe.load(pageURL, in: webView) == .init(adLoaded: false, ownImageLoaded: true, adElementHidden: true))
    }

    /// The bundled cookie lists are marked as such, and the blocking lists keep no rule of the
    /// EasyList Cookie List's own (its cosmetic rules were in the cosmetic list before).
    @Test func bundledCookieListsAreMarked() async throws {
        let directory = try #require(RuleListManifest.bundledDirectory)
        let manifest = try await RuleListManifest.load(from: directory)
        #expect(manifest.lists.contains { $0.kind == .cookieBanners })
        #expect(manifest.lists.first { $0.name == FixedChoices.priorityBlocklist }?.kind == .blocking)
        #expect(manifest.lists.first { $0.name == FixedChoices.cosmeticBlocklist }?.kind == .blocking)
    }

    /// Clear History and Data: every site gets blocking back, saved after the earlier saves.
    @Test func removingAllSiteChoicesSavesAnEmptyList() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = MemoryAllowListStore(["kept.example"])
        let blocker = ContentBlocker(allowListStore: allowList, store: store)
        blocker.setBlockingEnabled(false, forHost: "new.example")
        blocker.setBlockingEnabled(false, forHost: "private.example", isPrivate: true)
        blocker.removeAllSiteChoices()
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites.isEmpty)
        #expect(blocker.isBlockingEnabled(for: URL(string: "https://kept.example/")))
        #expect(blocker.isBlockingEnabled(for: URL(string: "https://private.example/"), isPrivate: true))
    }

    /// Cold compile time of each bundled list on its own, priority list first. A measurement for
    /// docs/decisions.md; the bound only catches a list that stopped compiling sensibly.
    @Test func compileTimePerList() async throws {
        let directory = try #require(RuleListManifest.bundledDirectory)
        let manifest = try await RuleListManifest.load(from: directory)
        var lines: [String] = []
        for list in ContentBlocker.compileOrder(manifest.lists) {
            let (store, url) = try makeTemporaryStore()
            defer { removeStore(at: url) }
            let json = try String(contentsOf: directory.appendingPathComponent(list.file), encoding: .utf8)
            let start = ContinuousClock.now
            let compiled = try await store.compileContentRuleList(forIdentifier: list.identifier, encodedContentRuleList: json)
            let time = ContinuousClock.now - start
            #expect(compiled != nil)
            #expect(time < .seconds(20), "\(list.name)")
            lines.append("\(list.name) \(list.ruleCount) rules \(milliseconds(time))")
        }
        print("[ContentBlocking] compile per list: " + lines.joined(separator: "; "))
    }

    private func log(_ label: String, _ report: ContentBlocker.PrepareReport) {
        let lists = report.lists
            .map { "\($0.identifier) (\($0.ruleCount) rules) \(milliseconds($0.duration))" }
            .joined(separator: ", ")
        print("[ContentBlocking] \(label): total \(milliseconds(report.duration)); \(lists)")
    }
}
#endif
