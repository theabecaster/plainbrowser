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
        let archive = FakeArchive([Self.archived("Swift by Sundell", "https://swiftbysundell.com/")])
        let model = TabSearchModel(
            isPrivate: true, openTabs: { [Self.open("Swift", "https://swift.org/")] }, archive: archive, onOpen: { _ in }, onRestore: { _ in }
        )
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

    @Test func picksReachTheShellAndARestoredRowLeaves() async {
        let tab = Self.open("Swift Forums", "https://forums.swift.org/")
        let old = Self.archived("Swift by Sundell", "https://swiftbysundell.com/")
        var opened: [TabID] = []
        var restored: [TabID] = []
        let model = TabSearchModel(
            isPrivate: false, openTabs: { [tab] }, archive: FakeArchive([old]),
            onOpen: { opened.append($0) }, onRestore: { restored.append($0.id) }
        )
        model.query = "swift"
        await model.archiveSettled()
        model.open(model.open[0])
        model.restore(model.archived[0])
        #expect(opened == [tab.id])
        #expect(restored == [old.id])
        #expect(model.archived.isEmpty)
    }

    @Test func overTheLimitTheSectionSaysToTypeMore() {
        let tabs = (0...FixedChoices.tabSearchOpenLimit).map { Self.open("Page \($0)", "https://example.com/\($0)") }
        let model = TabSearchModel(isPrivate: true, openTabs: { tabs }, archive: nil, onOpen: { _ in }, onRestore: { _ in })
        model.query = "page"
        #expect(model.open.count == FixedChoices.tabSearchOpenLimit)
        #expect(model.hasMoreOpen)
    }
}
