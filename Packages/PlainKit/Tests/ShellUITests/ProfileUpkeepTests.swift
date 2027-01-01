import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing

/// Every profile's database gets its daily maintenance, as the main one does.
@MainActor @Suite(.timeLimit(.minutes(2))) struct ProfileUpkeepTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "plain-upkeep-\(UUID().uuidString)")

    /// A profile's stored data with one visit past `historyMaxAge`.
    private func storedProfile() async throws -> (ProfileID, ProfileDataLocation) {
        let id = ProfileID(), location = ProfileDataLocation(directory: directory)
        let old = Date().addingTimeInterval(-FixedChoices.historyMaxAge - 86_400)
        try await seed(location.open(id), at: old)
        return (id, location)
    }

    private func seed(_ database: AppDatabase, at date: Date) async throws {
        await database.historyRecorder.record(HistoryVisit(url: URL(string: "https://old.example/")!, title: "Old", visitedAt: date))
        await database.historyRecorder.flush()
        #expect(try await database.recentVisits(limit: 10).count == 1)
    }

    @Test func anOpenedProfileIsPruned() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (work, location) = try await storedProfile()
        let databases = ProfileDatabases(main: { nil }, location: location, upkeepDelay: .zero)
        #expect(databases.upkeep.isEmpty, "nothing opens for it")
        let database = try #require(await databases.database(for: work))
        await databases.upkeep[work]?.value
        #expect(try await database.recentVisits(limit: 10).isEmpty)
    }

    /// With the app's own wait, so the removal comes well inside it. The removal itself waits for a
    /// release under way: the upkeep is let go before.
    @Test func aRemovedProfileIsLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (work, location) = try await storedProfile()
        let databases = ProfileDatabases(main: { nil }, location: location)
        let database = try #require(await databases.database(for: work))
        let waiting = try #require(databases.upkeep[work])
        let (started, start) = AsyncStream<Void>.makeStream(), (released, release) = AsyncStream<Void>.makeStream()
        let releasing = Task {
            await databases.releaseMemory { _ in
                start.finish()
                for await _ in released {}
            }
        }
        for await _ in started {}
        let removal = Task { await databases.remove(work) }
        await waiting.value
        // Read while the release holds the removal back: after it, the files are gone.
        #expect(try await database.recentVisits(limit: 10).count == 1)
        release.finish()
        await releasing.value
        await removal.value
        #expect(databases.upkeep.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: try #require(location.folder(for: work)).path))
    }
}
