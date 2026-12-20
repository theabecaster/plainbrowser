#if canImport(UIKit)
import BrowserCore
import Foundation
import Storage
import Testing
import UIKit
@testable import WebEngine

/// The M2 shell seams: a closed tab keeps its state file for Reopen Closed Tab, a saved tab reads
/// that file on first attach, and private tabs write nothing and share one separate data store.
@MainActor
@Suite(.serialized)
struct SavedTabTests {
    @Test func closingKeepsTheStateFileAndASavedTabComesBackWithItsHistory() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await harness.load("/b", in: tab)
        let id = tab.id
        harness.pool.close(tab, keepingSavedState: true)
        try await waitUntil("state written on close") { FileManager.default.fileExists(atPath: states.fileURL(for: id).path) }

        // Reopen Closed Tab: a saved tab with the same id, only its address until it attaches.
        let reopened = harness.pool.makeSavedTab(id: id, url: tab.url, title: "B")
        #expect(reopened.tier == .discarded)
        harness.pool.attach(reopened, to: harness.container)
        try await waitUntil("restored") { reopened.title == "B" && !reopened.isLoading && reopened.canGoBack }
        reopened.goBack()
        try await waitUntil("history came back") { reopened.title == "A" }
        harness.pool.close(reopened)
        try await waitUntil("deleted on a plain close") { !FileManager.default.fileExists(atPath: states.fileURL(for: id).path) }
    }

    /// D7: a state file that is there but can't be read (an I/O error, not a missing file) is
    /// never overwritten by the address the tab shows in its place: its history waits for a
    /// later read. Saves start again once the user goes to another page.
    @Test func anUnreadableStateFileIsKeptUntilTheUserNavigates() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await harness.load("/b", in: tab)
        let id = tab.id
        harness.pool.close(tab, keepingSavedState: true)
        let path = states.fileURL(for: id).path
        try await waitUntil("state written on close") { FileManager.default.fileExists(atPath: path) }
        await harness.pool.stateWritesSettled()
        let saved = try Data(contentsOf: URL(filePath: path))
        // Unreadable from here on: the read fails with a permission error.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        let reopened = harness.pool.makeSavedTab(id: id, url: harness.server.url("/b"), title: "B")
        harness.pool.attach(reopened, to: harness.container)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: reopened)
        #expect(!reopened.canGoBack, "the address alone stands in")
        // The save that follows the load has run (and written nothing).
        await harness.pool.slot(for: reopened)?.pendingSave?.value
        await harness.pool.stateWritesSettled()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try Data(contentsOf: URL(filePath: path)) == saved, "the file keeps the tab's history")

        // The user goes to another page: that page is the tab's now, and it is saved.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        try await harness.load("/a", in: reopened)
        try await waitUntil("saved again", timeout: .seconds(10)) {
            (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) != 0
        }
    }

    @Test func aSavedTabWithoutAFileLoadsItsAddress() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let url = harness.server.url("/a")
        let tab = harness.pool.makeSavedTab(id: UUID(), url: url, title: "A")
        harness.pool.attach(tab, to: harness.container)
        try await waitUntil("loaded") { tab.title == "A" && !tab.isLoading }
        #expect(!tab.canGoBack)
    }

    @Test func privateTabsWriteNothingAndShareTheirOwnStore() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let regular = harness.pool.makeTab()
        harness.pool.attach(regular, to: harness.container)
        try await harness.load("/a", in: regular)
        _ = try await harness.evaluate("localStorage.setItem('who', 'regular'); 0", in: regular)

        let first = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(first, to: harness.container)
        try await harness.load("/a", in: first)
        let seen = try await harness.evaluate("localStorage.getItem('who')", in: first)
        #expect(seen as? String == nil, "a private tab must not see regular storage")
        _ = try await harness.evaluate("localStorage.setItem('who', 'private'); 0", in: first)

        let second = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(second, to: harness.container)
        try await harness.load("/b", in: second)
        let shared = try await harness.evaluate("localStorage.getItem('who')", in: second)
        #expect(shared as? String == "private", "private tabs share one store")

        harness.pool.detach(first)
        harness.pool.detach(second)
        await harness.pool.saveAllTabs()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!FileManager.default.fileExists(atPath: states.fileURL(for: first.id).path))
        #expect(!FileManager.default.fileExists(atPath: harness.pool.thumbnails.fileURL(for: first.id).path))
        #expect(FileManager.default.fileExists(atPath: states.fileURL(for: regular.id).path))
    }
    /// A save that comes due while a navigation is in flight (the debounced save, or the app
    /// leaving the screen) must not keep that navigation: when it becomes a download, the tab is
    /// back on its page, and a relaunch must bring back that page, not download the file again
    /// (docs/feedback.md, 2026-12-06).
    @Test func aNavigationThatBecameADownloadIsNotWhatARestoredTabLoads() async throws {
        // The file's answer waits for the save, so the navigation is in flight when it runs.
        let saved = DispatchSemaphore(value: 0)
        let harness = try await Harness(tabStates: true, route: { request in
            guard request.path == "/slow.bin" else { return Pages.route(request) }
            _ = saved.wait(timeout: .now() + 10)
            return .data(Data(repeating: 7, count: 4096), type: "application/octet-stream",
                         headers: ["Content-Disposition": "attachment; filename=\"slow.bin\""])
        })
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        await harness.pool.saveAllTabs()

        let page = harness.server.url("/a")
        let file = harness.server.url("/slow.bin")
        _ = try await harness.evaluate("location.href = '/slow.bin'; 0", in: tab)
        try await waitUntil("the navigation is in flight") { tab.url == file }
        await harness.pool.saveAllTabs()
        saved.signal()
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        #expect(tab.url == page)

        // The app is killed and launched again: a new pool over the same files. The file would
        // answer at once now, so a download the restore starts shows.
        saved.signal()
        let relaunched = try await Harness(tabStates: true, directory: harness.directory)
        defer { relaunched.cleanUp() }
        let restored = relaunched.pool.makeSavedTab(id: tab.id, url: page, title: "A")
        relaunched.pool.attach(restored, to: relaunched.container)
        try await waitUntil("restored") {
            !relaunched.host.startedDownloads.isEmpty || (restored.title == "A" && !restored.isLoading)
        }
        // Time for a download the restore should not start.
        try await Task.sleep(for: .seconds(2))
        #expect(relaunched.host.startedDownloads.isEmpty, "the restored tab downloaded the file again")
        #expect(harness.server.requests.filter { $0.path == "/slow.bin" }.count == 1)
        #expect(restored.url == page)
    }

    /// The app leaves the screen while a tapped link is in flight, before the page's own save came
    /// due, and is killed there: the file must hold the page, so the relaunch neither loads the
    /// link nor finds no file.
    @Test func leavingTheScreenDuringANavigationSavesThePageTheTabShows() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let harness = try await Harness(tabStates: true, route: Self.slowFile(gate))
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let page = harness.server.url("/a")
        try await Self.startSlowFile(in: tab, harness)
        await harness.pool.saveAllTabs()

        // Killed here: the files as they are now are what the next launch finds.
        let killed = FileManager.default.temporaryDirectory.appending(path: "plain-c-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: harness.directory, to: killed)
        let file = try #require(try await states.read(for: tab.id), "nothing was saved for the tab")
        #expect(try TabRestorationState(encoded: file).url == page)
        #expect(tab.savedURL == page, "the tab's record must not name the navigation in flight")

        gate.signal()
        let relaunched = try await Harness(tabStates: true, directory: killed)
        defer { relaunched.cleanUp() }
        let restored = relaunched.pool.makeSavedTab(id: tab.id, url: page, title: "A")
        relaunched.pool.attach(restored, to: relaunched.container)
        try await Self.expectThePage(page, in: restored, relaunched, server: harness.server)
    }

    /// A tab closed while a tapped link is in flight keeps the page it showed: Reopen Closed Tab
    /// must not load the link (and download its file).
    @Test func closingDuringANavigationKeepsThePageTheTabShowed() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let harness = try await Harness(tabStates: true, route: Self.slowFile(gate))
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let page = harness.server.url("/a")
        try await Self.startSlowFile(in: tab, harness)
        #expect(tab.savedURL == page, "the tab's record must not name the navigation in flight")
        harness.pool.close(tab, keepingSavedState: true)
        await harness.pool.saveAllTabs()
        let file = try #require(try await states.read(for: tab.id), "nothing was saved for the tab")
        #expect(try TabRestorationState(encoded: file).url == page)

        gate.signal()
        let reopened = harness.pool.makeSavedTab(id: tab.id, url: page, title: "A")
        harness.pool.attach(reopened, to: harness.container)
        try await Self.expectThePage(page, in: reopened, harness, server: harness.server)
    }

    /// A hidden tab discarded (memory pressure) while a navigation is in flight comes back on the
    /// page it showed.
    @Test func discardingDuringANavigationKeepsThePageTheTabShowed() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let harness = try await Harness(tabStates: true, route: Self.slowFile(gate))
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let page = harness.server.url("/a")
        try await Self.startSlowFile(in: tab, harness)
        harness.pool.detach(tab)
        // A tab just hidden is protected until WebKit says whether its media plays.
        try await waitUntil("discarded") {
            harness.pool.handleMemoryWarning()
            return tab.tier == .discarded
        }
        #expect(tab.restoration?.url == page)
        #expect(tab.url == page)
        #expect(tab.savedURL == page, "the tab's record must not name the navigation in flight")
        await harness.pool.saveAllTabs()
        let file = try #require(try await states.read(for: tab.id), "nothing was saved for the tab")
        #expect(try TabRestorationState(encoded: file).url == page)

        gate.signal()
        harness.pool.attach(tab, to: harness.container)
        try await Self.expectThePage(page, in: tab, harness, server: harness.server)
    }

    /// `pushState` moves the tab without a navigation ending: the page kept for a navigation in
    /// flight must be the one the tab moved to, with its history.
    @Test func closingDuringANavigationKeepsWhereThePageMovedItself() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let harness = try await Harness(tabStates: true, route: Self.slowFile(gate))
        defer { harness.cleanUp() }
        let states = TabStateStore(directory: harness.directory.appending(path: "TabStates"))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let moved = harness.server.url("/b")
        _ = try await harness.evaluate("history.pushState({}, '', '/b'); 0", in: tab)
        // The kept page follows a moment later (the save's debounce).
        try await waitUntil("moved") {
            tab.url == moved && tab.canGoBack && harness.pool.slot(for: tab)?.committed?.url == moved
        }
        try await Self.startSlowFile(in: tab, harness)
        #expect(tab.savedURL == moved, "the tab's record must name where the page moved")
        harness.pool.close(tab, keepingSavedState: true)
        await harness.pool.saveAllTabs()
        let file = try #require(try await states.read(for: tab.id), "nothing was saved for the tab")
        #expect(try TabRestorationState(encoded: file).url == moved)

        gate.signal()
        let reopened = harness.pool.makeSavedTab(id: tab.id, url: moved, title: "A")
        harness.pool.attach(reopened, to: harness.container)
        try await Self.expectThePage(moved, title: "B", in: reopened, harness, server: harness.server)
        #expect(reopened.canGoBack)
    }

    /// A page that moves itself many times in a row (a feed, a map) has its state read once, after
    /// the last move: the read encodes the whole back-forward list on the main thread. A private
    /// tab is never saved, so nothing else reads it.
    @Test func aBurstOfMovesWithinThePageReadsItsStateOnce() async throws {
        let harness = try await Harness(tabStates: true)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        // Past the read that follows the load.
        let settle = EngineChoices.saveDebounce + .milliseconds(400)
        try await Task.sleep(for: settle)
        let before = harness.pool.keptStateReads
        for step in 1...6 {
            _ = try await harness.evaluate("history.pushState({}, '', '/a?step=\(step)'); 0", in: tab)
        }
        let last = harness.server.url("/a?step=6")
        try await waitUntil("moved") { tab.url == last && harness.pool.slot(for: tab)?.committed?.url == last }
        try await Task.sleep(for: settle)
        #expect(harness.pool.keptStateReads == before + 1)
    }

    /// The test site, with a file whose answer waits for `gate`: a navigation to it stays in flight.
    private static func slowFile(_ gate: DispatchSemaphore) -> @Sendable (TestServer.Request) -> TestServer.Response {
        { request in
            guard request.path == "/slow.bin" else { return Pages.route(request) }
            _ = gate.wait(timeout: .now() + 10)
            gate.signal()
            return .data(Data(repeating: 7, count: 4096), type: "application/octet-stream",
                         headers: ["Content-Disposition": "attachment; filename=\"slow.bin\""])
        }
    }

    private static func startSlowFile(in tab: Tab, _ harness: Harness) async throws {
        let file = harness.server.url("/slow.bin")
        _ = try await harness.evaluate("location.href = '/slow.bin'; 0", in: tab)
        // The request has reached the server: a tab closed before that never asks for the file.
        try await waitUntil("the navigation is in flight") {
            tab.url == file && harness.server.requests.contains { $0.path == "/slow.bin" }
        }
    }

    /// `tab` comes back on `page`, and nothing asks for the file a second time.
    private static func expectThePage(
        _ page: URL, title: String = "A", in tab: Tab, _ harness: Harness, server: TestServer
    ) async throws {
        try await waitUntil("restored") {
            !harness.host.startedDownloads.isEmpty || (tab.title == title && !tab.isLoading)
        }
        // Time for a download the restore should not start.
        try await Task.sleep(for: .seconds(2))
        #expect(harness.host.startedDownloads.isEmpty, "the restored tab downloaded the file")
        #expect(server.requests.filter { $0.path == "/slow.bin" }.count == 1)
        #expect(tab.url == page)
    }
}
#endif
