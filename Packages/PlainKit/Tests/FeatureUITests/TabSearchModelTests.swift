import BrowserCore
@testable import FeatureUI
import Foundation
import Storage
import Testing

/// Search Tabs over the switcher: open tabs live from memory, then archived ones; private
/// searches only private tabs; a failed archive read says so (docs/decisions.md, "Find an open tab").
@MainActor
@Suite struct TabSearchModelTests {
    static func open(_ title: String, _ url: String, ago: TimeInterval = 0) -> OpenTabSearch.Candidate {
        OpenTabSearch.Candidate(id: UUID(), url: URL(string: url)!, title: title, lastActiveAt: Date().addingTimeInterval(-ago))
    }

    static func archived(_ title: String, _ url: String) -> ArchivedTab {
        ArchivedTab(entry: TabEntry(id: TabID(), url: URL(string: url), title: title, createdAt: Date()), archivedAt: Date())
    }

    @Test func openTabsFirstThenArchivedOnes() async {
        let tabs = [Self.open("Swift Forums", "https://forums.swift.org/", ago: 5), Self.open("Recipes", "https://food.example/")]
        let archive = FakeArchive([Self.archived("Swift by Sundell", "https://swiftbysundell.com/"), Self.archived("News", "https://news.example/")])
        let model = TabSearchModel(isPrivate: false, openTabs: { tabs }, archive: archive, onOpen: { _ in }, onRestore: { _ in })
        #expect(model.isIdle)
        // The tabs' words fold off the main thread as the sheet opens.
        await model.foldSettled()
        model.query = "swift"
        // Open tabs answer on the keystroke, from memory.
        #expect(model.open.map(\.title) == ["Swift Forums"])
        #expect(!model.isArchiveLoaded)
        await model.archiveSettled()
        #expect(model.archived.map(\.title) == ["Swift by Sundell"])
        #expect(!model.hasNoResults)
        model.query = "nothing here"
        await model.archiveSettled()
        #expect(model.hasNoResults)
    }

    @Test func privateSearchesOnlyItsTabsNeverTheArchive() async {
        let archive = FakeArchive([Self.archived("Swift by Sundell", "https://swift.org/")])
        let tab = Self.open("Swift", "https://swift.org/")
        let model = TabSearchModel(
            isPrivate: true, openTabs: { [tab] }, archive: archive, onOpen: { _ in }, onRestore: { _ in }
        )
        await model.foldSettled()
        model.query = "swift"
        await model.archiveSettled()
        #expect(model.open.count == 1)
        #expect(model.archived.isEmpty)
        #expect(await archive.queries.isEmpty, "the archive is never read for private tabs")
    }

    @Test func aFailedArchiveReadSaysSoAndTryAgainReads() async {
        let archive = FakeArchive([Self.archived("Swift by Sundell", "https://swiftbysundell.com/")])
        let model = TabSearchModel(isPrivate: false, openTabs: { [] }, archive: archive, onOpen: { _ in }, onRestore: { _ in })
        await archive.failNextReadCall()
        model.query = "swift"
        await model.archiveSettled()
        #expect(model.archiveFailed)
        #expect(!model.hasNoResults, "a failure is not \"no results\"")
        await model.retry()
        #expect(!model.archiveFailed)
        #expect(model.archived.count == 1)
    }

    /// The archive changed in another window while the sheet is up: its archived results are
    /// read again, so a row that left the archive is never offered.
    @Test func archivedResultsFollowTheArchive() async {
        let gone = Self.archived("Swift by Sundell", "https://swiftbysundell.com/")
        let kept = Self.archived("Swift Forums", "https://forums.swift.org/")
        let archive = FakeArchive([gone, kept])
        let model = TabSearchModel(isPrivate: false, openTabs: { [] }, archive: archive, onOpen: { _ in }, onRestore: { _ in })
        model.archiveChanged()
        await model.archiveSettled()
        #expect(await archive.queries.isEmpty, "nothing typed: nothing to read")
        model.query = "swift"
        await model.archiveSettled()
        #expect(model.archived.map(\.id) == [gone.id, kept.id])

        await archive.remove(gone.id)
        model.archiveChanged()
        await model.archiveSettled()
        #expect(model.archived.map(\.id) == [kept.id])
    }

    /// A read already under way when the archive changes (a Try Again) answers for the archive
    /// as it was: it lands after the newer read and is dropped.
    @Test func anOlderReadLandingLastIsDropped() async {
        let gone = Self.archived("Swift by Sundell", "https://swiftbysundell.com/")
        let kept = Self.archived("Swift Forums", "https://forums.swift.org/")
        let archive = HeldOnceArchive([gone, kept])
        let model = TabSearchModel(isPrivate: false, openTabs: { [] }, archive: archive, onOpen: { _ in }, onRestore: { _ in })
        model.query = "swift"
        await model.archiveSettled()
        await archive.holdNextRead()
        let retry = Task { await model.retry() }
        await archive.waitForHeldRead()
        await archive.remove(gone.id)
        model.archiveChanged()
        await model.archiveSettled()
        #expect(model.archived.map(\.id) == [kept.id])
        await archive.release()
        await retry.value
        #expect(model.archived.map(\.id) == [kept.id], "the older answer never lands over the newer")
    }

    @Test func picksReachTheShellAndARestoredRowLeaves() async {
        let tab = Self.open("Swift Forums", "https://forums.swift.org/")
        let old = Self.archived("Swift by Sundell", "https://swiftbysundell.com/")
        var opened: [TabID] = []
        var restored: [TabID] = []
        let model = TabSearchModel(
            isPrivate: false, openTabs: { [tab] }, archive: FakeArchive([old]),
            onOpen: { opened.append($0) }, onRestore: { restored.append($0.id) }
        )
        await model.foldSettled()
        model.query = "swift"
        await model.archiveSettled()
        model.open(model.open[0])
        model.restore(model.archived[0])
        #expect(opened == [tab.id])
        #expect(restored == [old.id])
        #expect(model.archived.isEmpty)
    }

    @Test func overTheLimitTheSectionSaysToTypeMore() async {
        let tabs = (0...FixedChoices.tabSearchOpenLimit).map { Self.open("Page \($0)", "https://example.com/\($0)") }
        let model = TabSearchModel(isPrivate: true, openTabs: { tabs }, archive: nil, onOpen: { _ in }, onRestore: { _ in })
        await model.foldSettled()
        model.query = "page"
        #expect(model.open.count == FixedChoices.tabSearchOpenLimit)
        #expect(model.hasMoreOpen)
    }

    /// A tab renamed while the sheet is up is folded again off the main thread, and the results
    /// follow without another keystroke.
    @Test func aRenamedTabIsFoldedAgainAndTheResultsFollow() async {
        var tab = Self.open("Old name", "https://example.com/")
        let model = TabSearchModel(isPrivate: true, openTabs: { [tab] }, archive: nil, onOpen: { _ in }, onRestore: { _ in })
        await model.foldSettled()
        model.query = "new"
        #expect(model.open.isEmpty)
        tab.title = "New name"
        model.tabsChanged()
        await model.foldSettled()
        #expect(model.open.map(\.title) == ["New name"])
        // A tab that opened under the sheet joins too.
        let added = Self.open("Newer page", "https://example.org/")
        let both = TabSearchModel(isPrivate: true, openTabs: { [tab, added] }, archive: nil, onOpen: { _ in }, onRestore: { _ in })
        await both.foldSettled()
        both.query = "new"
        #expect(both.open.count == 2)
    }
}

extension FakeArchive {
    /// The tab left the archive (another window restored or deleted it).
    func remove(_ id: TabID) { tabs.removeAll { $0.id == id } }
}

/// An archive whose next read (after `holdNextRead`) answers with the tabs as they were when it
/// began, once `release` lets it go: an older read that ends after a newer one.
actor HeldOnceArchive: ArchiveStoring {
    private var tabs: [ArchivedTab]
    private var holdsNext = false
    private var isHolding = false
    private var held: CheckedContinuation<Void, Never>?
    private var arrived: CheckedContinuation<Void, Never>?

    init(_ tabs: [ArchivedTab]) { self.tabs = tabs }

    func holdNextRead() { holdsNext = true }
    func remove(_ id: TabID) { tabs.removeAll { $0.id == id } }

    func waitForHeldRead() async {
        if isHolding { return }
        await withCheckedContinuation { arrived = $0 }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func archivedTabs(matching query: String, limit: Int) async throws -> [ArchivedTab] {
        let snapshot = tabs
        if holdsNext {
            holdsNext = false
            isHolding = true
            arrived?.resume()
            arrived = nil
            await withCheckedContinuation { held = $0 }
        }
        return Array(snapshot.prefix(limit))
    }
}
