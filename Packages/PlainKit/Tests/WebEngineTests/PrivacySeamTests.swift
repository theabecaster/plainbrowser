#if canImport(UIKit)
import Foundation
import Storage
import Synchronization
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// What the pool tells the content rules about private web views, and what it forgets when
/// Clear History and Data has deleted the stored site choices (`siteSettingsWereCleared()`).
@Suite(.serialized) @MainActor
struct PrivacySeamTests {
    // MARK: The content-rules seam carries the web view's kind

    @Test func privateTabsWebViewIsAppliedAsPrivateFromCreationToEveryPage() async throws {
        let rules = RecordingRules()
        let harness = try await Harness(contentRules: rules)
        defer { harness.cleanUp() }
        let regular = harness.pool.makeTab()
        harness.pool.attach(regular, to: harness.container)
        try await harness.load("/a", in: regular)
        let secret = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(secret, to: harness.makePane(size: CGSize(width: 390, height: 780)))
        try await harness.load("/a", in: secret)
        try await harness.load("/b", in: secret)

        let regularController = try #require(harness.pool.existingWebView(for: regular)).configuration.userContentController
        let privateController = try #require(harness.pool.existingWebView(for: secret)).configuration.userContentController
        let regularApplies = rules.applied.filter { $0.controller == ObjectIdentifier(regularController) }
        let privateApplies = rules.applied.filter { $0.controller == ObjectIdentifier(privateController) }
        #expect(!regularApplies.isEmpty && regularApplies.allSatisfy { !$0.isPrivate })
        // Its creation (no page yet) and both pages.
        #expect(privateApplies.contains { $0.url == nil })
        #expect(privateApplies.contains { $0.url == harness.server.url("/a") })
        #expect(privateApplies.contains { $0.url == harness.server.url("/b") })
        #expect(privateApplies.allSatisfy { $0.isPrivate })
    }

    @Test func privateOpenersPopupIsAppliedAsPrivate() async throws {
        let rules = RecordingRules()
        let harness = try await Harness(contentRules: rules)
        defer { harness.cleanUp() }
        harness.host.childContainer = harness.makePane(size: CGSize(width: 390, height: 780))
        let opener = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(opener, to: harness.container)
        try await harness.load("/opener", in: opener)
        _ = try await harness.evaluate("window.open('/child'); 0", in: opener)
        try await waitUntil("child tab") { harness.host.opened.count == 1 }
        let child = harness.host.opened[0].child
        try await harness.waitForLoad(of: harness.server.url("/child"), in: child)
        let controller = try #require(harness.pool.existingWebView(for: child)).configuration.userContentController
        let applies = rules.applied.filter { $0.controller == ObjectIdentifier(controller) }
        #expect(!applies.isEmpty && applies.allSatisfy { $0.isPrivate })
        harness.pool.close(child)
    }

    @Test func linkPreviewIsAppliedAsItsTabsKind() async throws {
        let rules = RecordingRules()
        let harness = try await Harness(contentRules: rules)
        defer { harness.cleanUp() }
        let link = harness.server.url("/b")
        for isPrivate in [true, false] {
            var preview: UIViewController? = harness.pool.makeLinkPreview(link, isPrivate: isPrivate)
            let webView = try #require(preview?.view as? WKWebView)
            let controller = ObjectIdentifier(webView.configuration.userContentController)
            let applies = rules.applied.filter { $0.controller == controller }
            #expect(applies.count == 1)
            #expect(applies.first?.url == link && applies.first?.isPrivate == isPrivate)
            preview = nil
            // The preview's deinit releases the rules; UIKit may hold the controller until its
            // autorelease pool drains, so wait for the release rather than expect it at once.
            try await waitUntil("rules released") { rules.released.contains(controller) }
        }
    }

    // MARK: Clear History and Data

    @Test func clearingForgetsRememberedPermissionAnswersOfBothKinds() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let regular = harness.pool.makeTab()
        harness.pool.attach(regular, to: harness.container)
        try await harness.load("/a", in: regular)
        let secret = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(secret, to: harness.makePane(size: CGSize(width: 390, height: 780)))
        try await harness.load("/a", in: secret)
        harness.pool.setPermission(.camera, allowed: true, for: regular)
        harness.pool.setPermission(.microphone, allowed: false, for: secret)
        #expect(harness.pool.rememberedPermissions(for: regular) == [.camera: true])
        #expect(harness.pool.rememberedPermissions(for: secret) == [.microphone: false])

        harness.pool.siteSettingsWereCleared()
        #expect(harness.pool.rememberedPermissions(for: regular).isEmpty)
        #expect(harness.pool.rememberedPermissions(for: secret).isEmpty)
        // The private session's own answer is gone too, not only the copy Site Settings shows.
        try await harness.load("/b", in: secret)
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.pool.rememberedPermissions(for: secret).isEmpty)
    }

    @Test func aPermissionReadStartedBeforeTheClearIsDropped() async throws {
        let store = GatedPermissionStore()
        let harness = try await Harness(permissionStore: store)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let deadline = ContinuousClock.now + .seconds(15)
        while await store.waiting == 0 {
            if ContinuousClock.now > deadline { Issue.record("no read started"); return }
            try await Task.sleep(for: .milliseconds(5))
        }

        harness.pool.siteSettingsWereCleared()
        // The read in flight answers the deleted row; every later read answers what is left.
        await store.open(first: [.camera: true], then: [.microphone: false])
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.pool.rememberedPermissions(for: tab).isEmpty)

        // The next page's read is kept, and the stale one never lands over it.
        try await harness.load("/b", in: tab)
        try await waitUntil("next read") { harness.pool.rememberedPermissions(for: tab) == [.microphone: false] }
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.pool.rememberedPermissions(for: tab) == [.microphone: false])
    }

    /// The race: the user answers a prompt, Clear History and Data deletes the stored answers,
    /// then the answer's write reaches the database, all before the pool hears of the clear. The
    /// answer must not be remembered past the clear (on `dev` before the fix it was).
    @Test func anAnswerGivenJustBeforeTheClearIsNotRemembered() async throws {
        let database = try AppDatabase.inMemory()
        let store = ClearFirstPermissionStore(database: database)
        let harness = try await Harness(permissionStore: store)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let site = "https://a.example"

        // Motion: no iOS switch of its own, so the simulator never has it off for Plain.
        #expect(await harness.pool.decide([.motion], site: site, for: tab))
        #expect(harness.host.permissionAsks.count == 1)
        #expect(store.clears == 1, "the clear's delete ran between the answer and its write")
        #expect(try await database.sitePermissions(forSite: site).isEmpty, "the answer went with the clear")

        // The pool hears of the clear; an answer given after it is remembered as usual.
        harness.pool.siteSettingsWereCleared()
        store.stopClearing()
        #expect(await harness.pool.decide([.motion], site: site, for: tab))
        #expect(harness.host.permissionAsks.count == 2)
        #expect(try await database.sitePermissions(forSite: site) == ["motion": true])
    }

    /// The other order: the delete commits while the prompt is up (the user answered just before
    /// it, and the answer's task resumes after it), the pool not yet told. Not remembered.
    @Test func anAnswerWhoseClearCommitsWhileThePromptIsUpIsNotRemembered() async throws {
        let database = try AppDatabase.inMemory()
        let store = ClearFirstPermissionStore(database: database)
        store.stopClearing()
        let harness = try await Harness(permissionStore: store)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let site = "https://a.example"
        harness.host.whilePermissionAsks = { try? await database.clearSiteSettings() }

        #expect(await harness.pool.decide([.motion], site: site, for: tab))
        #expect(database.sitePermissionClears == 1)
        #expect(try await database.sitePermissions(forSite: site).isEmpty, "the answer went with the clear")
    }

    @Test func afterTheClearAPrivateTabIsAskedAgain() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        // Motion: no iOS switch of its own, so the simulator never has it off for Plain.
        #expect(await harness.pool.decide([.motion], site: "example.com", for: tab))
        #expect(await harness.pool.decide([.motion], site: "example.com", for: tab))
        #expect(harness.host.permissionAsks.count == 1, "remembered for the private session")

        harness.pool.siteSettingsWereCleared()
        harness.host.permissionAnswer = false
        #expect(await !harness.pool.decide([.motion], site: "example.com", for: tab))
        #expect(harness.host.permissionAsks.count == 2, "the private answer went with the clear")
        // The new answer is kept for the rest of the session.
        #expect(await !harness.pool.decide([.motion], site: "example.com", for: tab))
        #expect(harness.host.permissionAsks.count == 2)
    }

    @Test func clearingForgetsThePrivateSessionsZoomAndDesktopChoices() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let first = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(first, to: harness.container)
        try await harness.load("/a", in: first)
        first.zoomIn()
        #expect(first.pageZoom > 1)
        first.setContentModeOverride(.desktop)
        try await waitUntil("desktop", timeout: .seconds(10)) { first.contentMode == .desktop && !first.isLoading }

        harness.pool.siteSettingsWereCleared()
        let second = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(second, to: harness.makePane(size: CGSize(width: 390, height: 780)))
        try await harness.load("/a", in: second)
        #expect(second.pageZoom == 1)
        #expect(second.contentMode == .mobile)
    }

    @Test func clearingForgetsThePrivateSessionsPageAppearance() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        await tab.setPageAppearance(.off)
        #expect(!harness.pool.pageAppearanceChoices(isPrivate: true).sites.isEmpty)
        #expect(harness.pool.pageAppearanceChoices(isPrivate: false).sites.isEmpty)

        harness.pool.siteSettingsWereCleared()
        #expect(harness.pool.pageAppearanceChoices(isPrivate: true).sites.isEmpty)
    }
}

/// A permission store in a real database whose every write first lets Clear History and Data's
/// delete run (`clearSiteSettings`), as when the delete lands between the user's answer and its
/// write. Writes the way the app's store does: the mark read as the prompt went up, checked in the write.
nonisolated private final class ClearFirstPermissionStore: SitePermissionStore {
    let database: AppDatabase
    private let state = Mutex((clears: 0, clearing: true))
    var clears: Int { state.withLock { $0.clears } }

    init(database: AppDatabase) {
        self.database = database
    }

    func stopClearing() { state.withLock { $0.clearing = false } }

    func isAllowed(_ permission: SitePermission, forSite site: String) async -> Bool? {
        try? await database.sitePermission(permission.rawValue, forSite: site)
    }

    func setAllowed(_ allowed: Bool, _ permission: SitePermission, forSite site: String) async {
        await setAllowed(allowed, [permission], forSite: site, ifNotClearedSince: nil)
    }

    func clearMark() -> Int? { database.sitePermissionClears }

    func setAllowed(_ allowed: Bool, _ permissions: [SitePermission], forSite site: String, ifNotClearedSince mark: Int?) async {
        if state.withLock({ $0.clearing }) {
            try? await database.clearSiteSettings()
            state.withLock { $0.clears += 1 }
        }
        try? await database.setSitePermissions(allowed, permissions.map(\.rawValue), forSite: site, ifNotClearedSince: mark)
    }
}

/// A permission store whose site reads wait until the test opens it. The reads that waited
/// answer `first`; every read after the opening answers `then`.
private actor GatedPermissionStore: SitePermissionStore {
    private var gate: [CheckedContinuation<[SitePermission: Bool], Never>] = []
    private var later: [SitePermission: Bool]?
    var waiting: Int { gate.count }

    func isAllowed(_ permission: SitePermission, forSite site: String) -> Bool? { nil }
    func setAllowed(_ allowed: Bool, _ permission: SitePermission, forSite site: String) {}

    func answers(forSite site: String) async -> [SitePermission: Bool] {
        if let later { return later }
        return await withCheckedContinuation { gate.append($0) }
    }

    func open(first: [SitePermission: Bool], then: [SitePermission: Bool]) {
        later = then
        for waiter in gate { waiter.resume(returning: first) }
        gate = []
    }
}
#endif
