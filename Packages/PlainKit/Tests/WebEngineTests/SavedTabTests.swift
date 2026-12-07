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
}
#endif
