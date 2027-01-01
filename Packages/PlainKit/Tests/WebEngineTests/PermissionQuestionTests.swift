#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import WebEngine

/// A site has one open permission question per session; what else it asks for waits.
@MainActor
struct PermissionQuestionTests {
    private let site = "https://meet.example"
    private let store: WatchedPermissionStore

    /// Not a default value: the compiler then refuses the actor (Swift 6.4).
    init() { store = WatchedPermissionStore() }

    /// A harness whose prompts stay up until the test answers them, and a tab on screen.
    private func makeHarness(isPrivate: Bool = false) async throws -> (Harness, Tab) {
        let harness = try await Harness(permissionStore: store)
        harness.host.holdsPermissionAsks = true
        let tab = harness.pool.makeTab(isPrivate: isPrivate)
        harness.pool.attach(tab, to: harness.container)
        return (harness, tab)
    }

    private func ask(_ permissions: [SitePermission], site: String? = nil, in harness: Harness, for tab: Tab) -> Task<Bool, Never> {
        let site = site ?? self.site
        return Task { await harness.pool.decide(permissions, site: site, for: tab) }
    }

    private func waitForAsks(_ count: Int, in harness: Harness) async throws {
        try await waitUntil("prompt \(count)") { harness.host.permissionAsks.count >= count }
    }

    /// Time for a request whose reads of the store were `reads` in all to ask, if it were to.
    private func settle(afterReads reads: Int = 0) async throws {
        try await waitUntilAsync("read \(reads)") { await store.reads >= reads }
        try await Task.sleep(for: .milliseconds(200))
    }

    @Test func aNoHoldsForTheWiderRequestThatWaited() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let camera = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let both = ask([.camera, .microphone], in: harness, for: tab)
        try await settle(afterReads: 3)
        #expect(harness.host.permissionAsks.count == 1, "one question at a time")

        harness.host.answerPermissionAsk(false)
        #expect(await !camera.value)
        harness.host.answerAllPermissionAsks(true)
        #expect(await !both.value)
        #expect(harness.host.permissionAsks.count == 1, "a No just given is not asked again")
        #expect(await store.answers(forSite: site) == [.camera: false])
    }

    @Test func aYesHoldsAndOnlyTheRestIsAsked() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let camera = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let both = ask([.camera, .microphone], in: harness, for: tab)
        try await settle(afterReads: 3)

        harness.host.answerPermissionAsk(true)
        #expect(await camera.value)
        try await waitForAsks(2, in: harness)
        harness.host.answerAllPermissionAsks(false)
        #expect(await !both.value)
        #expect(harness.host.permissionAsks.map(\.permissions) == [[.camera], [.microphone]])
        #expect(await store.answers(forSite: site) == [.camera: true, .microphone: false])
    }

    @Test func equalRequestsShowOnePrompt() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let first = ask([.camera, .microphone], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let second = ask([.camera, .microphone], in: harness, for: tab)
        try await settle(afterReads: 4)
        harness.host.answerAllPermissionAsks(true)
        #expect(await first.value)
        #expect(await second.value)
        #expect(harness.host.permissionAsks.count == 1)
    }

    @Test func aNoThatCouldNotBeStoredHoldsForTheRequestThatWaited() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        await store.dropWrites()
        let first = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let second = ask([.camera], in: harness, for: tab)
        try await settle(afterReads: 2)
        harness.host.answerPermissionAsk(false)
        #expect(await !first.value)
        harness.host.answerAllPermissionAsks(true)
        #expect(await !second.value)
        #expect(harness.host.permissionAsks.count == 1)
    }

    /// The page may ask again, and gets the question again.
    @Test(arguments: [false, true])
    func aQuestionNobodyAnsweredIsANoForThisOnce(isPrivate: Bool) async throws {
        let (harness, tab) = try await makeHarness(isPrivate: isPrivate)
        defer { harness.cleanUp() }
        try await harness.load("/a", in: tab)
        let site = try #require(tab.url.flatMap { WebViewPool.site(of: $0) })
        let first = ask([.camera, .microphone], site: site, in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        harness.host.answerPermissionAsk(nil)
        #expect(await !first.value)
        #expect(await harness.pool.siteChoices(for: tab).permissions.answers(forSite: site).isEmpty)
        #expect(harness.pool.rememberedPermissions(for: tab).isEmpty)

        harness.host.answerAllPermissionAsks(true)
        #expect(await harness.pool.decide([.camera, .microphone], site: site, for: tab))
        #expect(harness.host.permissionAsks.count == 2)
        #expect(await harness.pool.siteChoices(for: tab).permissions.answers(forSite: site) == [.camera: true, .microphone: true])
    }

    /// Or the next question would open the moment Plain closed this one.
    @Test func aQuestionNobodyAnsweredEndsTheRequestsThatWaited() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let camera = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let both = ask([.camera, .microphone], in: harness, for: tab)
        let motion = ask([.motion], in: harness, for: tab)
        try await settle(afterReads: 4)
        harness.host.answerPermissionAsk(nil)
        #expect(await !camera.value)
        harness.host.answerAllPermissionAsks(true)
        #expect(await !both.value)
        #expect(await !motion.value)
        #expect(harness.host.permissionAsks.count == 1)
        #expect(await store.answers(forSite: site).isEmpty)
    }

    /// The request still read the stored answers as the question ended.
    @Test func aQuestionNobodyAnsweredEndsTheRequestsThatRead() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let camera = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        await store.holdReads(of: .microphone)
        let both = ask([.camera, .microphone], in: harness, for: tab)
        try await waitUntilAsync("held read") { await store.heldReads == 1 }
        harness.host.answerPermissionAsk(nil)
        #expect(await !camera.value)
        harness.host.answerAllPermissionAsks(true)
        await store.releaseReads()
        #expect(await !both.value)
        #expect(harness.host.permissionAsks.count == 1)
    }

    @Test func anotherSiteDoesNotWait() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let first = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let second = ask([.camera], site: "https://other.example", in: harness, for: tab)
        try await waitForAsks(2, in: harness)
        harness.host.answerPermissionAsk(false)
        harness.host.answerPermissionAsk(true)
        #expect(await !first.value)
        #expect(await second.value)
    }

    /// The request read the camera's answer before it was given, and the microphone's after.
    @Test func answersReadAcrossTheEndOfAQuestionAreReadAgain() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let camera = ask([.camera], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        await store.holdReads(of: .microphone)
        let both = ask([.camera, .microphone], in: harness, for: tab)
        try await waitUntilAsync("held read") { await store.heldReads == 1 }

        harness.host.answerPermissionAsk(false)
        #expect(await !camera.value)
        harness.host.answerAllPermissionAsks(true)
        await store.releaseReads()
        #expect(await !both.value)
        #expect(harness.host.permissionAsks.count == 1)
        #expect(await store.answers(forSite: site) == [.camera: false])
    }

    @Test func theAnswerAfterItsPrivateSessionEndedIsANo() async throws {
        let (harness, tab) = try await makeHarness(isPrivate: true)
        defer { harness.cleanUp() }
        let asked = ask([.motion], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let waiting = ask([.motion], in: harness, for: tab)
        try await settle()

        harness.pool.endPrivateSession()
        harness.host.answerAllPermissionAsks(true)
        #expect(await !asked.value)
        #expect(await !waiting.value)
        #expect(harness.host.permissionAsks.count == 1)
    }

    /// The answer is the asking request's alone, this once.
    @Test func afterAClearTheRequestThatWaitedAsksForItself() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let asked = ask([.motion], in: harness, for: tab)
        try await waitForAsks(1, in: harness)
        let waiting = ask([.motion], in: harness, for: tab)
        try await settle(afterReads: 2)

        harness.pool.siteSettingsWereCleared()
        harness.host.answerPermissionAsk(true)
        #expect(await asked.value)
        // Not `waitForAsks`: without a second prompt the counts below say so.
        try await settle()
        harness.host.answerAllPermissionAsks(false)
        #expect(await !waiting.value)
        #expect(harness.host.permissionAsks.count == 2)
        #expect(await store.answers(forSite: site) == [.motion: false])
    }
}

/// Remembers in memory, and can hold the reads of one permission.
private actor WatchedPermissionStore: SitePermissionStore {
    private var stored: [String: [SitePermission: Bool]] = [:]
    private var heldPermission: SitePermission?
    private var held: [CheckedContinuation<Void, Never>] = []
    private var dropsWrites = false
    private(set) var reads = 0
    var heldReads: Int { held.count }

    /// As when the disk is full.
    func dropWrites() { dropsWrites = true }

    func holdReads(of permission: SitePermission) { heldPermission = permission }

    func releaseReads() {
        heldPermission = nil
        for read in held { read.resume() }
        held = []
    }

    func isAllowed(_ permission: SitePermission, forSite site: String) async -> Bool? {
        if permission == heldPermission { await withCheckedContinuation { held.append($0) } }
        reads += 1
        return stored[site]?[permission]
    }

    func setAllowed(_ allowed: Bool, _ permission: SitePermission, forSite site: String) {
        if !dropsWrites { stored[site, default: [:]][permission] = allowed }
    }

    func answers(forSite site: String) -> [SitePermission: Bool] { stored[site] ?? [:] }
}
#endif
