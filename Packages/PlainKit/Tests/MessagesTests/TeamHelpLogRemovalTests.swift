import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Review r21: removing the help log after a delete tells a failure, so the erase stays owed
/// (`MessagesService.eraseTeamHelpIfOwed`). Review r22: the log has one owner (`TeamLogStore`),
/// so an erase is never undone by a write, and an owed erase keeps the old log unread.
struct TeamHelpLogRemovalTests {
    private struct Log: Codable, Equatable { var text: String }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-helplog-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func clean(_ folder: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    /// The removal itself: gone, or never there, is done; a folder it may not write is not.
    @Test func helpLogRemovalTellsAFailure() throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        #expect(TeamLogStore.remove(file), "a log that was never there")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        #expect(!TeamLogStore.remove(file), "a removal that failed")
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(TeamLogStore.remove(file))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// A write a chat made before the erase, arriving after it, never brings the log back; a chat
    /// opened after the erase writes again.
    @Test func aWriteFromBeforeAnEraseIsDropped() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let store = TeamLogStore()
        let (_, old) = await store.open(file)
        await store.write(Log(text: "before"), to: file, lease: old)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(await store.erase(file))
        await store.write(Log(text: "late"), to: file, lease: old)
        #expect(!FileManager.default.fileExists(atPath: file.path), "a write from before the erase brought the log back")
        let (data, new) = await store.open(file)
        #expect(data == nil)
        await store.write(Log(text: "after"), to: file, lease: new)
        let back = try JSONDecoder().decode(Log.self, from: Data(contentsOf: file))
        #expect(back == Log(text: "after"))
    }

    /// While the engine owes an erase (here: its removal failed), the old log is neither read nor
    /// written; once the erase is done and settled, a chat reads and writes again.
    @Test func anOwedEraseKeepsTheOldLogUnread() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let owed = Owed(true)
        let store = TeamLogStore(eraseOwed: { await owed.value })
        let (data, lease) = await store.open(file)
        #expect(data == nil, "a chat opened while the erase is owed read the deleted log")
        await store.write(Log(text: "new"), to: file, lease: lease)
        let kept = try JSONDecoder().decode(Log.self, from: Data(contentsOf: file))
        #expect(kept == Log(text: "deleted chat"), "a write while the erase is owed")

        #expect(await store.erase(file))
        await owed.set(false)
        await store.settle(file)
        let (after, next) = await store.open(file)
        #expect(after == nil)
        await store.write(Log(text: "new"), to: file, lease: next)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}

/// Whether the engine owes an erase, as a test sets it.
private actor Owed {
    var value: Bool
    init(_ value: Bool) { self.value = value }
    func set(_ value: Bool) { self.value = value }
}
