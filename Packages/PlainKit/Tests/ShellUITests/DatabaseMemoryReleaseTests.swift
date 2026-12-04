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

        let released = ReleasedDatabases()
        await databases.releaseMemory { await released.add($0) }
        // Personal's and Work's; never the deleted profile's, and nothing opens for a profile
        // never shown.
        let ids = await released.ids
        #expect(ids.count == 2)
        #expect(Set(ids) == [ObjectIdentifier(main), ObjectIdentifier(workDatabase)])

        // The real release leaves the databases working.
        await databases.releaseMemory()
        try await main.addFavorite(url: URL(string: "https://example.com")!, title: "Example")
        #expect(try await main.favorites().count == 1)
        try await workDatabase.addFavorite(url: URL(string: "https://example.org")!, title: nil)
        #expect(try await workDatabase.favorites().count == 1)
    }
}

private actor ReleasedDatabases {
    var ids: [ObjectIdentifier] = []
    func add(_ database: AppDatabase) { ids.append(ObjectIdentifier(database)) }
}
