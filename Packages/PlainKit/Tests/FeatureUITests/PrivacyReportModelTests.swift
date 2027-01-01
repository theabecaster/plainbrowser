import BrowserCore
@testable import FeatureUI
import Foundation
import Storage
import Synchronization
import Testing
#if os(iOS)
import SwiftUI
import UIKit
#endif

/// The last 30 days on screen follow a clear made anywhere else.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct PrivacyReportModelTests {
    /// The database's report, keeping the last one it gave.
    private final class Store: PrivacyReportStoring {
        let database: AppDatabase
        let last = Mutex<PrivacyReportSummary?>(nil)

        init(_ database: AppDatabase) { self.database = database }

        func privacyReport() async throws -> PrivacyReportSummary {
            let summary = try await database.privacyReport()
            last.withLock { $0 = summary }
            return summary
        }

        func privacyReportChanges() -> AsyncStream<Void> { database.privacyReportChanges() }
    }

    /// Its first read waits until the second has ended.
    private actor SlowFirstRead: PrivacyReportStoring {
        private var reads = 0
        private var held: CheckedContinuation<Void, Never>?

        func privacyReport() async throws -> PrivacyReportSummary {
            reads += 1
            guard reads == 1 else { return .empty }
            await withCheckedContinuation { held = $0 }
            return PrivacyReportSummary(trackerCount: 1, siteCount: 1, trackers: [.init(name: "a.example", count: 1)], sites: [])
        }

        var isHeld: Bool { held != nil }
        func release() { held?.resume() }
        nonisolated func privacyReportChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    }

    private func store() async throws -> Store {
        let database = try AppDatabase.inMemory()
        await database.recordBlockedTrackers(["a.example"], onHost: "news.test")
        await database.recordBlockedTrackers(["a.example"], onHost: "shop.test")
        return Store(database)
    }

    /// At most 30 s. The main thread is left free between looks, so SwiftUI's tasks run.
    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < end {
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { next.resume() } }
        }
        try #require(done(), what)
    }

    @Test func anOlderReadNeverReplacesANewerOne() async throws {
        let store = SlowFirstRead()
        let model = PrivacyReportModel(store: store)
        let first = Task { await model.load() }
        while await !store.isHeld { await Task.yield() }
        await model.load()
        #expect(model.summary == .empty)
        await store.release()
        await first.value
        #expect(model.summary == .empty)
    }

    /// Fails from its second read on, and its changes never start.
    private actor FailingLater: PrivacyReportStoring {
        private var reads = 0

        func privacyReport() async throws -> PrivacyReportSummary {
            reads += 1
            guard reads == 1 else { throw URLError(.cannotOpenFile) }
            return PrivacyReportSummary(trackerCount: 1, siteCount: 1, trackers: [.init(name: "a.example", count: 1)], sites: [])
        }

        nonisolated func privacyReportChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    }

    @Test func aReadThatFailsLeavesNoOldList() async throws {
        let model = PrivacyReportModel(store: FailingLater())
        await model.follow()
        #expect(model.summary?.trackerCount == 1, "read once even with no changes to follow")
        await model.load()
        #expect(model.loadFailed)
        #expect(model.summary == nil)
    }

    #if os(iOS)
    private func show(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 812))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    @Test func aPagesReportFollowsAClearElsewhere() async throws {
        let store = try await store()
        let model = PrivacyReportModel(store: store)
        let page = PageTrackersReport(site: "news.test", trackers: [("a.example", ["a.example"])], isPrivate: false)
        let window = show(PagePrivacyReportView(page: page, model: model))
        defer { window.isHidden = true }
        try await wait("the last 30 days") { model.summary?.siteCount == 2 }
        try await store.database.deleteHistory(for: URL(string: "https://shop.test/a")!)
        try await wait("a page deleted in History takes its site") { model.summary?.siteCount == 1 }
        try await store.database.clearHistory(since: nil)
        try await wait("a clear empties it") { model.summary?.isEmpty == true }
    }

    @Test func settingsFollowsAClearElsewhere() async throws {
        let store = try await store()
        let settings = SettingsModel(store: store.database, clearer: RecordingClearer(), about: testAbout)
        let window = show(SettingsView(model: settings, privacyReport: store))
        defer { window.isHidden = true }
        try await wait("the last 30 days") { store.last.withLock { $0?.siteCount == 2 } }
        try await store.database.deleteHistory(for: URL(string: "https://shop.test/a")!)
        try await wait("a page deleted in History takes its site") { store.last.withLock { $0?.siteCount == 1 } }
        try await store.database.clearHistory(since: nil)
        try await wait("a clear empties it") { store.last.withLock { $0?.isEmpty == true } }
    }
    #endif
}
