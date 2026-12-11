import Foundation
@testable import Messages
import Testing

/// Review r21: removing the help log after a delete from another phone tells a failure, so the
/// erase stays owed (`MessagesService.eraseTeamHelpIfOwed`).
struct TeamHelpLogRemovalTests {
    /// The removal itself: gone, or never there, is done; a folder it may not write is not.
    @Test func helpLogRemovalTellsAFailure() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-helplog-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let file = folder.appending(path: "a.json")
        #expect(MessagesService.removeHelpLog(file), "a log that was never there")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        #expect(!MessagesService.removeHelpLog(file), "a removal that failed")
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(MessagesService.removeHelpLog(file))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
