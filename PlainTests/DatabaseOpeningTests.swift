import BrowserCore
@testable import Plain
import ShellUI
import Storage
import XCTest

/// iCloud set-up after the first frame: what it asks of the database is part of its opening.
@MainActor
final class DatabaseOpeningTests: XCTestCase {
    /// The tabs menu waits for the database itself (`ProfileDatabases`), so its read can be the
    /// first thing after the opening.
    func testTheFirstReadAfterTheOpeningFindsDevicesHeld() async throws {
        let whenSyncing = try await devicesInTheFirstRead(syncs: true)
        XCTAssertEqual(whenSyncing, [], "held until sync releases them")
        let without = try await devicesInTheFirstRead(syncs: false)
        XCTAssertEqual(without, ["pad"], "without sync nothing is held: the read above means something")
    }

    private func devicesInTheFirstRead(syncs: Bool) async throws -> [String] {
        let opening = Task(priority: .userInitiated) {
            await AppServices.openDatabase(syncs: syncs) {
                let database = try AppDatabase.inMemory()
                let tab = DeviceTab(url: URL(string: "https://example.com")!, title: "Example", profileID: Profile.defaultID, lastActiveAt: Date())
                try await database.saveOtherDevice(OtherDevice(id: "pad", name: "iPad", kind: .pad, updatedAt: Date(), tabs: [tab]))
                return database
            }
        }
        let profiles = ProfileDatabases(main: { await opening.value }, location: ProfileDataLocation(directory: nil))
        let database = await profiles.database(for: Profile.defaultID)
        return try await XCTUnwrap(database).otherDevices().map(\.id)
    }
}
