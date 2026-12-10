import BrowserCore
import BrowserImport
@testable import FeatureUI
import Foundation
import Storage
import Testing

/// The import screen's steps: read, summary, import, result; failures in one sentence; Cancel;
/// the destination said when it matters.
@MainActor
@Suite struct ImportModelTests {
    nonisolated static let page = ImportedPage(url: URL(string: "https://a.example/")!, title: "A", date: Date(), count: 2)
    nonisolated static let contents = ImportContents(
        favorites: [ImportedFavorite(url: URL(string: "https://f.example/")!, title: "F")],
        readingList: [],
        historySources: [
            HistorySource(id: 0, name: nil, pages: [page]),
            HistorySource(id: 1, name: "Work", pages: [page, page]),
        ]
    )

    private func model(
        profile: String? = nil, fromPrivate: Bool = false,
        read: @escaping ImportModel.Reader = { _ in ImportModelTests.contents },
        write: @escaping ImportModel.Writer = { _, _, _ in var result = ImportResult(); result.favorites = 1; result.offered = 3; return result }
    ) -> ImportModel {
        ImportModel(
            destination: .init(profileName: profile, fromPrivateWindow: fromPrivate), offersSystemImport: false,
            read: read, write: write
        )
    }

    private func settle(_ model: ImportModel, until done: (ImportModel) -> Bool) async {
        for _ in 0..<200 where !done(model) { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func readShowsTheSummaryWithTheWindowsProfileHistory() async {
        let model = model(profile: "Work")
        model.read([URL(fileURLWithPath: "/tmp/none.zip")], removeAfter: false)
        #expect(model.phase == .reading)
        await settle(model) { $0.phase == .ready }
        #expect(model.historySource == 1, "the history named like the window's profile")
        // Plural keys: the catalog's one form ("1 Favorite") is not in package tests.
        #expect(model.summary.map(\.title) == [String(localized: "\(1) Favorites"), "2 History Pages"])
        #expect(model.summaryFooter == "Into Work.")
        model.historySource = 0
        #expect(model.summary.map(\.title) == [String(localized: "\(1) Favorites"), String(localized: "\(1) History Pages")])
    }

    @Test func importingEndsWithWhatWasAdded() async {
        let model = model()
        model.read([URL(fileURLWithPath: "/tmp/none.zip")], removeAfter: false)
        await settle(model) { $0.phase == .ready }
        model.startImport()
        #expect(model.phase == .importing)
        await settle(model) { if case .done = $0.phase { true } else { false } }
        guard case .done(let result) = model.phase else { Issue.record("not done"); return }
        #expect(ImportModel.resultText(result) == "Added \(Wording.importCount(1, .favorites, sentence: true)). 2 were already in Plain.")
    }

    @Test func failuresAreOneSentenceAndKeepTheScreen() async {
        let unreadable = model(read: { _ in throw ImportFailure.unreadable })
        unreadable.read([URL(fileURLWithPath: "/tmp/x")], removeAfter: false)
        await settle(unreadable) { $0.failure != nil }
        #expect(unreadable.failure == "Plain can't read this file.")
        #expect(unreadable.phase == .idle)

        let empty = model(read: { _ in throw ImportFailure.nothingToImport })
        empty.read([URL(fileURLWithPath: "/tmp/x")], removeAfter: false)
        await settle(empty) { $0.failure != nil }
        #expect(empty.failure == "This file has nothing Plain can import.")

        struct Broken: Error {}
        let failing = model(write: { _, _, _ in throw Broken() })
        failing.read([URL(fileURLWithPath: "/tmp/x")], removeAfter: false)
        await settle(failing) { $0.phase == .ready }
        failing.startImport()
        await settle(failing) { $0.failure != nil }
        #expect(failing.failure == "Plain couldn't finish the import. Try again.")
        #expect(failing.phase == .ready, "Import stays, to try again")
    }

    @Test func aSecondFileWhileBusyIsRefused() async {
        let model = model(read: { _ in try await Task.sleep(for: .seconds(5)); return ImportModelTests.contents })
        model.read([URL(fileURLWithPath: "/tmp/a")], removeAfter: false)
        model.read([URL(fileURLWithPath: "/tmp/b")], removeAfter: false)
        #expect(model.failure == "An import is already running.")
        model.cancel()
        #expect(model.phase == .idle)
    }

    /// The privacy warning's wording is the contract here: from a private window, the import goes
    /// into the regular data, and the summary says so.
    @Test func privateWindowsSayWhereTheImportGoes() {
        let model = model(fromPrivate: true)
        model.receive(Self.contents)
        #expect(model.summaryFooter.hasPrefix("They go into your regular favorites, history and reading list, not private browsing."))
    }

    @Test func resultWords() {
        var all = ImportResult()
        all.offered = 4
        #expect(ImportModel.resultText(all) == "Everything in this file is already in Plain.")
        var some = ImportResult()
        some.favorites = 212; some.historyPages = 3_401; some.readingList = 2; some.offered = 3_615
        #expect(ImportModel.resultText(some) == "Added 212 favorites, 3,401 history pages, and 2 reading list pages.")
        some.stopped = true
        #expect(ImportModel.resultText(some).hasPrefix("Import stopped. Added"))
        var cleared = ImportResult()
        cleared.stopped = true; cleared.historyCleared = true
        #expect(ImportModel.resultText(cleared) == "The import stopped because history was cleared.")
    }
}
