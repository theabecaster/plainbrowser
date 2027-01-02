// The real bundled lists compile cold in about 50 s, so these run on the iOS package run
// (`xcodebuild test -scheme PlainKit-Package -destination ...`) and `swift test` on macOS skips
// them. They do pass on macOS WebKit.
#if os(iOS)
import BrowserCore
@testable import ContentBlocking
import CryptoKit
import Foundation
import PlainTestSupport
import Testing
import WebKit

@MainActor
@Suite(.serialized) struct ContentBlockerTests {
    /// The warm launch is a new store object and a new blocker on the same folder.
    @Test func compilesOnceThenLooksUp() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }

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

    /// Never on a site with blocking off, and a new token once what is attached changes.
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

        // The ad image never reaches the network layer, and the ad element is hidden.
        let newsURL = PageProbe.url(host: "news.example")
        let newsController = WKUserContentController()
        blocker.apply(to: newsController, forMainFrameURL: newsURL)
        let newsView = WKWebView(frame: .zero, configuration: probe.configuration(controller: newsController))
        let blocked = try await probe.load(newsURL, in: newsView)
        #expect(blocked == .init(adLoaded: false, ownImageLoaded: true, adElementHidden: true))
        #expect(!probe.requestedURLs.contains { $0.host == "ad.doubleclick.net" })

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

        blocker.apply(to: newsController, forMainFrameURL: otherURL)
        #expect(try await probe.load(otherURL, in: newsView).adLoaded == false)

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

        let allowList = MemoryAllowListStore(["kept.example"])
        let early = ContentBlocker(allowListStore: allowList, store: store)
        early.setBlockingEnabled(false, forHost: "early.example")
        await early.prepare()
        await early.waitForPendingSaves()
        #expect(await allowList.sites == ["kept.example", "early.example"])
    }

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

    /// A failed read leaves the choices unread, never empty (`LaunchRead`): blocking stays on,
    /// nothing is saved over the stored sets, and the edits made meanwhile go on top once the read
    /// works.
    @Test func aFailedChoicesReadGoesAgainAndSavesNothingOverThem() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = UnreadableAllowListStore(sites: ["kept.example"], openedPages: ["opened.example"])
        let blocker = ContentBlocker(allowListStore: allowList, store: store, readRetryDelay: .seconds(600))
        await blocker.waitForPendingSaves()
        #expect(blocker.isBlockingEnabled(for: URL(string: "https://kept.example/")), "not read yet: blocking stays on")
        blocker.setBlockingEnabled(false, forHost: "new.example")
        blocker.openPageAnyway(host: "other.example")
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["kept.example"], "nothing saved over the stored allow-list")
        #expect(await allowList.openedPages == ["opened.example"], "nothing saved over the stored Open Anyway set")

        await allowList.heal()
        await blocker.allowListReadFinished()
        #expect(!blocker.isBlockingEnabled(for: URL(string: "https://kept.example/")), "the stored choice applies after the retry")
        #expect(!blocker.isBlockingEnabled(for: URL(string: "https://new.example/")))
        #expect(blocker.isPageOpenedAnyway(URL(string: "https://opened.example/")))
        #expect(blocker.isPageOpenedAnyway(URL(string: "https://other.example/")))
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["kept.example", "new.example"])
        #expect(await allowList.openedPages == ["opened.example", "other.example"])
    }

    /// An Open Anyway set that cannot be read holds back neither the allow-list's choices nor their
    /// saves.
    @Test func anUnreadableOpenAnywaySetLeavesTheAllowListWorking() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = UnreadableAllowListStore(sites: ["kept.example"], openedPages: ["opened.example"], failsAllowed: false)
        let blocker = ContentBlocker(allowListStore: allowList, store: store, readRetryDelay: .seconds(600))
        await blocker.waitForPendingSaves()
        #expect(!blocker.isBlockingEnabled(for: URL(string: "https://kept.example/")), "the allow-list is read")
        blocker.setBlockingEnabled(false, forHost: "new.example")
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["kept.example", "new.example"], "a new choice is saved")
        #expect(!blocker.isPageOpenedAnyway(URL(string: "https://opened.example/")), "the Open Anyway set is not read yet")
        #expect(await allowList.openedPages == ["opened.example"], "nothing saved over it")
    }

    /// Both empty sets are saved at once, and the read that comes after is not taken over the
    /// clear.
    @Test func aClearWhileTheChoicesAreUnreadSavesEmptySets() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let allowList = UnreadableAllowListStore(sites: ["kept.example"], openedPages: ["opened.example"])
        let blocker = ContentBlocker(allowListStore: allowList, store: store, readRetryDelay: .seconds(600))
        await blocker.waitForPendingSaves()
        blocker.removeAllSiteChoices()
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites.isEmpty, "the cleared allow-list is saved")
        #expect(await allowList.openedPages.isEmpty, "the cleared Open Anyway set is saved")
        let reads = await allowList.reads
        await blocker.allowListReadFinished()
        #expect(await allowList.reads == reads, "no read after the clear")
        await allowList.heal()
        await blocker.allowListReadFinished()
        #expect(blocker.isBlockingEnabled(for: URL(string: "https://kept.example/")), "the read does not bring a cleared choice back")
        #expect(!blocker.isPageOpenedAnyway(URL(string: "https://opened.example/")))
    }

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

    /// Until the new lists compile, the previously compiled list stays attached, so the page is
    /// still blocked.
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

    /// The old lists stand in only while the compiles run: an old list can carry rules a fix took
    /// out.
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

    /// Stand-ins take their kind from their names.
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
        #expect(blocker.attachedIdentifiers(for: openedController).isEmpty)
        #expect(blocker.attachedIdentifiers(for: otherController) == [old])

        let report = await preparing.value
        #expect(report.failures.count == 1)
        #expect(blocker.ruleLists.isEmpty)
        #expect(blocker.attachedIdentifiers(for: otherController).isEmpty)
    }

    /// Reader's page gets the lists that stop loads, and none where the site's blocking is off.
    @Test func loadRulesLeaveOutWhatHidesOrRefusesPages() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent("plain-lists-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        let rules = Data(#"[{"trigger":{"url-filter":"x"},"action":{"type":"block"}}]"#.utf8)
        let hash = SHA256.hash(data: rules).map { String(format: "%02x", $0) }.joined()
        let kinds: [(String, RuleListManifest.Kind)] = [
            ("blocklist-01", .blocking), (FixedChoices.cosmeticBlocklist, .blocking), ("blocklist-03", .blocking),
            ("blocklist-pages", .pages), ("blocklist-cookies-01", .cookieBanners),
        ]
        for (name, _) in kinds { try rules.write(to: resources.appendingPathComponent("\(name).json")) }
        try JSONEncoder().encode(RuleListManifest(lists: kinds.map {
            .init(name: $0.0, file: "\($0.0).json", sha256: hash, ruleCount: 1, kind: $0.1)
        })).write(to: resources.appendingPathComponent("manifest.json"))

        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(["off.example"]), store: store, resourceDirectory: resources)
        #expect(await blocker.prepare().failures.isEmpty)
        func names(_ page: String, loadsOnly: Bool) -> [String] {
            let controller = WKUserContentController()
            defer { blocker.release(controller) }
            if loadsOnly {
                blocker.applyLoadRules(to: controller, forMainFrameURL: URL(string: page), isPrivate: false)
            } else {
                blocker.apply(to: controller, forMainFrameURL: URL(string: page))
            }
            return blocker.attachedIdentifiers(for: controller).compactMap { id in kinds.first { id.hasPrefix($0.0 + "-") }?.0 }.sorted()
        }
        #expect(names("https://on.example/", loadsOnly: false) == kinds.map(\.0).sorted())
        #expect(names("https://on.example/", loadsOnly: true) == ["blocklist-01", "blocklist-03"])
        #expect(names("https://off.example/", loadsOnly: true) == [])
    }

    /// A list from an older manifest format could block the page the user opened, and its kind is
    /// unknown.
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

    /// The cosmetic list is looked up under its format-1 identifier
    /// (`RuleListManifest.keptIdentifiers`) and attached at once, but a restored page still waits
    /// for the priority list.
    @Test func formatChangeLooksUpTheUnchangedCosmeticList() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let tiny = #"[{"trigger":{"url-filter":"x"},"action":{"type":"css-display-none","selector":".ad"}}]"#
        let kept = "blocklist-02-01780d703678a0d0"
        let legacy = "blocklist-01-0000000000000000"
        for identifier in [kept, legacy] {
            _ = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: tiny)
        }
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store)
        let waiting = Task { await blocker.firstRulesAttached(); return blocker.ruleLists.compactMap(\.identifier) }
        let preparing = Task { await blocker.prepare() }
        while !blocker.ruleLists.contains(where: { $0.identifier == kept }) && !blocker.isReady { await Task.yield() }
        #expect(!blocker.isReady, "every list compiled before the kept one could be seen")

        let report = await preparing.value
        #expect(report.failures.isEmpty, "\(report.failures)")
        let compiled = report.lists.filter(\.compiled).map(\.identifier)
        let lookedUp = report.lists.filter { !$0.compiled }.map(\.identifier)
        print("[ContentBlocking] format change: looked up \(lookedUp); compiled \(compiled)")
        #expect(lookedUp == [kept])
        #expect(!compiled.isEmpty && !compiled.contains(kept))
        #expect(report.removedStale == [legacy])
        #expect(await store.availableIdentifiers()?.contains(kept) == true)
        let atRelease = await waiting.value
        #expect(atRelease.contains { $0.hasPrefix(FixedChoices.priorityBlocklist + "-") }, "released with \(atRelease)")
    }

    /// The gate is a quiet main thread: WebKit parses the list there. The first compile never
    /// waits, because a restored page waits for it.
    @Test func compilesAfterTheFirstWaitForTheGate() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let rule = { (filter: String) in #"[{"trigger":{"url-filter":"\#(filter)"},"action":{"type":"block"}}]"# }
        let directory = try TopFrameTests.writeLists([
            ("blocklist-01", rule("one"), nil), ("blocklist-03", rule("three"), nil), ("blocklist-pages", rule("page"), "pages"),
        ])
        defer { removeStore(at: directory) }
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: directory)
        let attachedAtGate = GateLog()
        blocker.compileGate = { attachedAtGate.counts.append(blocker.ruleLists.count) }
        let report = await blocker.prepare()
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(attachedAtGate.counts == [1, 2])
        #expect(blocker.ruleLists.count == 3)
    }

    /// The page has its protection at once, so that one compile waits for the gate too.
    @Test func aCompileAfterProtectionIsInWaitsForTheGate() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let one = #"[{"trigger":{"url-filter":"one"},"action":{"type":"block"}}]"#
        let directory = try TopFrameTests.writeLists([
            ("blocklist-01", one, nil), ("blocklist-03", #"[{"trigger":{"url-filter":"three"},"action":{"type":"block"}}]"#, nil),
        ])
        defer { removeStore(at: directory) }
        let hash = SHA256.hash(data: Data(one.utf8)).map { String(format: "%02x", $0) }.joined()
        _ = try await store.compileContentRuleList(forIdentifier: "blocklist-01-f2-\(hash.prefix(16))", encodedContentRuleList: one)
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: directory)
        let attachedAtGate = GateLog()
        blocker.compileGate = { attachedAtGate.counts.append(blocker.ruleLists.count) }
        let report = await blocker.prepare()
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.lists.filter(\.compiled).count == 1)
        #expect(attachedAtGate.counts == [1])
    }

    /// A restored page still waits for a network list, so the next one compiles at once for it.
    @Test func aFailedPriorityListKeepsTheRestoredPageWaitingForANetworkList() async throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let cosmetic = #"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".ad"}}]"#
        let directory = try TopFrameTests.writeLists([
            ("blocklist-01", "not json", nil), ("blocklist-02", cosmetic, nil),
            ("blocklist-03", #"[{"trigger":{"url-filter":"three"},"action":{"type":"block"}}]"#, nil),
        ])
        defer { removeStore(at: directory) }
        let hash = SHA256.hash(data: Data(cosmetic.utf8)).map { String(format: "%02x", $0) }.joined()
        _ = try await store.compileContentRuleList(forIdentifier: "blocklist-02-f2-\(hash.prefix(16))", encodedContentRuleList: cosmetic)
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store, resourceDirectory: directory)
        let attachedAtGate = GateLog()
        blocker.compileGate = { attachedAtGate.counts.append(blocker.ruleLists.count) }
        let waiting = Task { await blocker.firstRulesAttached(); return blocker.ruleLists.compactMap(\.identifier) }
        let report = await blocker.prepare()
        #expect(report.failures.count == 1)
        let atRelease = await waiting.value
        #expect(atRelease.contains { $0.hasPrefix("blocklist-03-") }, "released with \(atRelease)")
        #expect(attachedAtGate.counts.isEmpty, "the page needed both compiles at once")
    }

    /// A site the session left alone follows the regular choice, also when that changes later.
    @Test func privateChoicesFollowLaterRegularOnes() throws {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let blocker = ContentBlocker(allowListStore: MemoryAllowListStore(), store: store)
        let a = URL(string: "https://a.example/")!
        let b = URL(string: "https://m.b.example/")!
        let c = URL(string: "https://c.example/")!

        blocker.openPageAnyway(host: "a.example")
        blocker.forgetOpenedPage(host: "a.example", isPrivate: true)
        blocker.openPageAnyway(host: "b.example")
        blocker.openPageAnyway(host: "c.example", isPrivate: true)
        blocker.forgetOpenedPage(host: "c.example")
        #expect(blocker.isPageOpenedAnyway(a) && !blocker.isPageOpenedAnyway(a, isPrivate: true))
        #expect(blocker.isPageOpenedAnyway(b, isPrivate: true), "a later regular choice reaches the private session")
        #expect(!blocker.isPageOpenedAnyway(c) && blocker.isPageOpenedAnyway(c, isPrivate: true))
        blocker.forgetOpenedPage(host: "m.b.example", isPrivate: true)
        #expect(!blocker.isPageOpenedAnyway(b, isPrivate: true) && blocker.isPageOpenedAnyway(b))

        blocker.setBlockingEnabled(false, forHost: "a.example")
        blocker.setBlockingEnabled(true, forHost: "a.example", isPrivate: true)
        blocker.setBlockingEnabled(false, forHost: "b.example")
        #expect(!blocker.isBlockingEnabled(for: a) && blocker.isBlockingEnabled(for: a, isPrivate: true))
        #expect(!blocker.isBlockingEnabled(for: b, isPrivate: true))

        blocker.endPrivateSession()
        #expect(blocker.isPageOpenedAnyway(b, isPrivate: true) && !blocker.isPageOpenedAnyway(c, isPrivate: true))
        #expect(!blocker.isBlockingEnabled(for: a, isPrivate: true))
    }

    /// It never reaches the store and goes with the session.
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

        let privateController = WKUserContentController()
        blocker.apply(to: privateController, forMainFrameURL: pageURL, isPrivate: true, cookieBannersOff: false)
        let privateView = WKWebView(frame: .zero, configuration: probe.configuration(controller: privateController))
        #expect(try await probe.load(pageURL, in: privateView).adLoaded == true)
        let regularController = WKUserContentController()
        blocker.apply(to: regularController, forMainFrameURL: pageURL, isPrivate: false, cookieBannersOff: false)
        let regularView = WKWebView(frame: .zero, configuration: probe.configuration(controller: regularController))
        #expect(try await probe.load(pageURL, in: regularView).adLoaded == false)

        blocker.setBlockingEnabled(true, forHost: "regular.example", isPrivate: true)
        #expect(blocker.isBlockingEnabled(for: regularOff, isPrivate: true))
        #expect(!blocker.isBlockingEnabled(for: regularOff))

        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["regular.example"])
        #expect(await allowList.saveCount == 0, "a private choice is never saved")

        blocker.setBlockingEnabled(false, forHost: "later.example")
        #expect(!blocker.isBlockingEnabled(for: PageProbe.url(host: "later.example"), isPrivate: true))

        blocker.endPrivateSession()
        #expect(blocker.isBlockingEnabled(for: pageURL, isPrivate: true))
        #expect(!blocker.isBlockingEnabled(for: regularOff, isPrivate: true))
        #expect(try await probe.load(pageURL, in: privateView).adLoaded == false, "detached lists come back")
        await blocker.waitForPendingSaves()
        #expect(await allowList.sites == ["regular.example", "later.example"])
    }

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

        // Before any navigation applies the rules again.
        blocker.apply(to: controller, forMainFrameURL: pageURL, isPrivate: true, cookieBannersOff: true)
        blocker.removeAllSiteChoices()
        #expect(try await probe.load(pageURL, in: webView) == .init(adLoaded: false, ownImageLoaded: true, adElementHidden: true))
    }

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

    /// WebKit parses the JSON on the calling (main) thread before it compiles on its own queue. A
    /// measurement: the bound only catches a list that stopped compiling sensibly. It compiles
    /// everything again, so it runs only with PLAIN_SLOW_TESTS=1.
    @Test(.enabled(if: SlowTests.enabled, "slow; runs with PLAIN_SLOW_TESTS=1")) func compileTimePerList() async throws {
        let directory = try #require(RuleListManifest.bundledDirectory)
        let manifest = try await RuleListManifest.load(from: directory)
        var lines: [String] = []
        for list in ContentBlocker.compileOrder(manifest.lists) {
            // As the app reads it: an NSString made off the main thread.
            let json = try await RuleListManifest.readJSON(of: list, in: directory).value as String
            let time = try await timedCompile(json, identifier: list.identifier)
            #expect(time.total < .seconds(20), "\(list.name)")
            lines.append("\(list.name) \(list.ruleCount) rules \(milliseconds(time.total)) (main \(milliseconds(time.main)))")
        }
        print("[ContentBlocking] compile per list: " + lines.joined(separator: "; "))
    }

    /// The priority list cut into chunks of its block rules, each with every exception (as the
    /// generator writes each list). Only with `PLAIN_COMPILE_CHUNKS=1`
    /// (`TEST_RUNNER_PLAIN_COMPILE_CHUNKS=1` through xcodebuild).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAIN_COMPILE_CHUNKS"] == "1"))
    func compileTimeByChunkSize() async throws {
        let directory = try #require(RuleListManifest.bundledDirectory)
        let manifest = try await RuleListManifest.load(from: directory)
        let list = try #require(manifest.lists.first { $0.name == FixedChoices.priorityBlocklist })
        let data = try Data(contentsOf: directory.appendingPathComponent(list.file))
        let rules = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let isException = { (rule: [String: Any]) in (rule["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" }
        let blocks = rules.filter { !isException($0) }
        let exceptions = rules.filter(isException)
        for size in [blocks.count, 16_000, 8_000, 4_000] {
            var lines: [String] = []
            for (index, chunkStart) in stride(from: 0, to: blocks.count, by: size).enumerated() {
                let chunk = Array(blocks[chunkStart..<min(chunkStart + size, blocks.count)]) + exceptions
                let json = try #require(String(data: try JSONSerialization.data(withJSONObject: chunk), encoding: .utf8))
                let time = try await timedCompile(json as NSString as String, identifier: "chunk-\(size)-\(index)")
                lines.append("\(chunk.count) rules \(milliseconds(time.total)) (main \(milliseconds(time.main)))")
            }
            print("[ContentBlocking] priority list in chunks of \(size) blocks: " + lines.joined(separator: "; "))
        }
    }

    /// The whole time, and the time the call held the main thread, before WebKit's queue took over.
    private func timedCompile(_ json: String, identifier: String) async throws -> (total: Duration, main: Duration) {
        let (store, url) = try makeTemporaryStore()
        defer { removeStore(at: url) }
        let clock = ContinuousClock()
        let start = clock.now
        let held = HeldTime()
        let compiled: WKContentRuleList? = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: list) }
            }
            held.value = clock.now - start
        }
        #expect(compiled != nil, "\(identifier)")
        return (clock.now - start, held.value)
    }

    private func log(_ label: String, _ report: ContentBlocker.PrepareReport) {
        let lists = report.lists
            .map { "\($0.identifier) (\($0.ruleCount) rules) \(milliseconds($0.duration))" }
            .joined(separator: ", ")
        print("[ContentBlocking] \(label): total \(milliseconds(report.duration)); \(lists)")
    }
}

@MainActor private final class GateLog {
    var counts: [Int] = []
}

private final class HeldTime: @unchecked Sendable {
    var value: Duration = .zero
}
#endif
