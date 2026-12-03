import BrowserCore
import Foundation
@testable import Storage
import Testing

/// The private tabs a relaunch brings back (docs/decisions.md, "Private tabs come back, locked").
@Suite struct PrivateTabsStoreTests {
    private func makeStore() -> (PrivateTabsStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PrivateTabs-\(UUID().uuidString)")
        return (PrivateTabsStore(fileURL: folder.appending(path: "PrivateTabs.plist")), folder)
    }

    private func tab(_ name: String) -> SavedPrivateTab {
        SavedPrivateTab(
            id: UUID(), url: URL(string: "https://\(name).example/")!, title: name,
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2),
            interactionState: Data(name.utf8)
        )
    }

    @Test func keepsTabsWithTheirHistory() async {
        let (store, folder) = makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await store.read() == .windows([]), "no file: nothing kept")
        let windows = [SavedPrivateWindow(id: UUID(), tabs: [tab("a"), tab("b")])]
        #expect(await store.write(windows))
        #expect(await store.read() == .windows(windows))
    }

    /// A private split comes back as a split: its two tabs, their sides and its focused half.
    @Test func keepsSplits() async {
        let (store, folder) = makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (a, b, c) = (tab("a"), tab("b"), tab("c"))
        let split = TabSplit(tabs: [b.id, a.id], focused: 1)
        let windows = [SavedPrivateWindow(id: UUID(), tabs: [a, b, c], splits: [split])]
        #expect(await store.write(windows))
        guard case .windows(let read) = await store.read() else { return #expect(Bool(false)) }
        #expect(read.first?.splits == [split])
        #expect(read.first?.splits?.first?.tabs == [b.id, a.id] && read.first?.splits?.first?.focused == 1)
    }

    /// The last private tab gone: nothing of them stays on disk.
    @Test func noTabsLeaveNoFile() async {
        let (store, folder) = makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await store.write([SavedPrivateWindow(id: UUID(), tabs: [tab("a")])]))
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(await store.write([SavedPrivateWindow(id: UUID(), tabs: [])]))
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(await store.write([]), "nothing to delete is fine")
    }

    /// A file that does not decode is nothing kept, never a failed launch.
    @Test func damagedFileReadsAsNone() async throws {
        let (store, folder) = makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: store.fileURL)
        #expect(await store.read() == .windows([]))
    }
}
