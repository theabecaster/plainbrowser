import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing

/// The app frees every open database's memory on a memory warning and on entering the background
/// (docs/research/own-sqlite-design.md, risk R8): the events reach the release, and the release
/// reaches the main database and every open profile database, without opening one.
@MainActor @Suite struct DatabaseMemoryReleaseTests {
    private final class Counter {
        var count = 0
    }

    @Test func eachEventReleasesAndABurstFoldsIntoOneMore() async {
        let center = NotificationCenter()
        let warning = Notification.Name("test.memoryWarning")
        let background = Notification.Name("test.background")
        let releases = Counter()
        let release = DatabaseMemoryRelease(center: center, events: [warning, background]) { releases.count += 1 }

        center.post(name: warning, object: nil)
        await release.current?.value
        #expect(releases.count == 1)

        center.post(name: background, object: nil)
        await release.current?.value
        #expect(releases.count == 2)

        // Three events while one release runs: that one, then one more.
        center.post(name: warning, object: nil)
        center.post(name: background, object: nil)
        center.post(name: warning, object: nil)
        await release.current?.value
        #expect(releases.count == 4)

        center.post(name: Notification.Name("test.other"), object: nil)
        #expect(release.current == nil)
    }

    @Test func releasesTheMainAndEveryOpenProfileDatabaseOnly() async throws {
        let main = try AppDatabase.inMemory()
        let databases = ProfileDatabases(main: { main }, location: ProfileDataLocation(directory: nil))
        let work = ProfileID(), gone = ProfileID()
        let workDatabase = try #require(await databases.database(for: work))
        _ = try #require(await databases.database(for: gone))
        await databases.remove(gone)

        let gate = ReleaseGate(holding: nil)
        await databases.releaseMemory { await gate.release($0) }
        // Personal's and Work's; never the deleted profile's, and nothing opens for a profile
        // never shown.
        #expect(await gate.released == [ObjectIdentifier(main), ObjectIdentifier(workDatabase)])

        // The real release leaves the databases working.
        await databases.releaseMemory()
        try await main.addFavorite(url: URL(string: "https://example.com")!, title: "Example")
        #expect(try await main.favorites().count == 1)
        try await workDatabase.addFavorite(url: URL(string: "https://example.org")!, title: nil)
        #expect(try await workDatabase.favorites().count == 1)
    }

    /// A profile removed while the release works on another database is never released after.
    @Test func aProfileRemovedDuringTheReleaseIsSkipped() async throws {
        let main = try AppDatabase.inMemory()
        let databases = ProfileDatabases(main: { main }, location: ProfileDataLocation(directory: nil))
        let work = ProfileID()
        _ = try #require(await databases.database(for: work))

        let gate = ReleaseGate(holding: ObjectIdentifier(main))
        let release = Task { await databases.releaseMemory { await gate.release($0) } }
        await gate.waitUntilHeld()
        await databases.remove(work)
        await gate.open()
        await release.value
        #expect(await gate.released == [ObjectIdentifier(main)])
    }

    /// Removing a profile whose release is under way waits for that release to end first.
    @Test func removalWaitsForTheProfilesReleaseUnderWay() async throws {
        let main = try AppDatabase.inMemory()
        let databases = ProfileDatabases(main: { main }, location: ProfileDataLocation(directory: nil))
        let work = ProfileID()
        let workDatabase = try #require(await databases.database(for: work))

        let gate = ReleaseGate(holding: ObjectIdentifier(workDatabase))
        let release = Task { await databases.releaseMemory { await gate.release($0) } }
        await gate.waitUntilHeld()
        let removal = Task {
            await databases.remove(work)
            await gate.log("removed")
        }
        for _ in 0..<50 { await Task.yield() }
        #expect(await gate.events == [])
        await gate.open()
        await removal.value
        await release.value
        #expect(await gate.events == ["released", "removed"])
        #expect(await databases.database(for: work) == nil)
    }
}

/// Records each release, and holds the release of one database until opened.
private actor ReleaseGate {
    private let holding: ObjectIdentifier?
    private var isOpen = false
    private var held = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var released: [ObjectIdentifier] = []
    private(set) var events: [String] = []

    init(holding: ObjectIdentifier?) {
        self.holding = holding
    }

    func release(_ database: AppDatabase) async {
        let id = ObjectIdentifier(database)
        released.append(id)
        if id == holding, !isOpen {
            held = true
            heldWaiters.forEach { $0.resume() }
            heldWaiters = []
            await withCheckedContinuation { openWaiters.append($0) }
            events.append("released")
        }
    }

    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func open() {
        isOpen = true
        openWaiters.forEach { $0.resume() }
        openWaiters = []
    }

    func log(_ event: String) {
        events.append(event)
    }
}
