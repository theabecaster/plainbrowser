import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Profiles: the list in the main database (with sync marks), and a profile's own database
/// (in memory, as tests and isolated runs open it) with its own favorites and history.
@Suite struct ProfilesScenarios {
    @Test func profiles() async throws {
        let run = try ScenarioRun("Profiles")
        let db = run.database, i = run.inputs
        let work = Fixed.id(0x200), play = Fixed.id(0x201)
        func save(_ profiles: [Profile]) async {
            db.tabSession.enqueue(.session(TabSession(profiles: profiles)))
            await db.tabSession.flush()
        }
        let personal = Profile(id: Profile.defaultID, name: i.text("Personal"))
        try await db.startSyncTracking(now: i.date(Fixed.date(0)))
        try await run.step("save [personal, work]") { await save([personal, Profile(id: work, name: i.text("Work"))]) }
        try await run.step("save [personal, work, play]") {
            await save([personal, Profile(id: work, name: i.text("Work")), Profile(id: play, name: i.text("Play 🎮"))])
        }
        try await run.step("rename work") {
            await save([personal, Profile(id: work, name: i.text("Job")), Profile(id: play, name: i.text("Play 🎮"))])
        }
        try await run.step("move play first") {
            await save([Profile(id: play, name: i.text("Play 🎮")), personal, Profile(id: work, name: i.text("Job"))])
        }
        try await run.step("delete work") { await save([Profile(id: play, name: i.text("Play 🎮")), personal]) }
        try await run.step("savedProfiles()") { try await db.savedProfiles() }
        try await run.step("syncOutbox()") { try await db.syncOutbox() }
        try await run.step("loadTabSession().profiles") { try await db.loadTabSession().profiles }
        try run.finish()

        let location = ProfileDataLocation(directory: nil)
        let profileRun = try ScenarioRun("ProfileDatabase", database: try await location.open(play))
        profileRun.witnessFrecency([.insert])
        let p = profileRun.inputs
        let pdb = profileRun.database
        try await profileRun.step("folder(for: play)") { location.folder(for: play) }
        try await profileRun.step("addFavorite in profile database") { try await pdb.addFavorite(url: p.url("https://play.example/"), title: p.text("Play")) }
        try await profileRun.step("record visit; flush") {
            await pdb.historyRecorder.record(HistoryVisit(url: p.url("https://play.example/"), title: p.text("Play"), visitedAt: p.date(Fixed.date(5))))
            await pdb.historyRecorder.flush()
        }
        try await profileRun.step("addressBarCandidates(play)") { try await pdb.addressBarCandidates(for: p.text("play")) }
        try await profileRun.step("storedProfiles() in memory") { await location.storedProfiles() }
        try profileRun.finish()
    }

    /// A profile's database on disk: its folder, listing and removal (no SQL to capture beyond
    /// opening; the transcript-free part of `ProfileDataLocation`).
    @Test func profileFolders() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "plain-s0-profiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let location = ProfileDataLocation(directory: root)
        let id = Fixed.id(0x201)
        let database = try await location.open(id)
        try await database.addFavorite(url: URL(string: "https://disk.example/")!, title: nil)
        #expect(try await database.favorites().count == 1)
        #expect(await location.storedProfiles() == [id])
        #expect(location.folder(for: id)?.lastPathComponent == id.uuidString)
        await location.remove(id)
        #expect(await location.storedProfiles().isEmpty)
    }
}
