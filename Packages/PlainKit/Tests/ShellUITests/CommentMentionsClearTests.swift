import Foundation
@testable import ShellUI
@testable import Storage
import Testing

/// The delivery rows, the take-backs and the Remove My Name marks. The engine's own side is in
/// `CommentMentionsEngineTests`.
@MainActor struct CommentMentionsClearTests {
    @MainActor final class Calls {
        var count = 0
    }

    @Test func test46_test51f_clearHistoryAndDataClearsTheCommentMentions() async throws {
        let database = try AppDatabase.inMemory()
        let calls = Calls()
        var clearer = LiveBrowsingDataClearer(database: database, settle: {}, notices: NotificationCenter())
        clearer.clearCommentMentions = {
            calls.count += 1
            return true
        }
        try await clearer.clearHistoryAndData()
        #expect(calls.count == 1)
    }

    @Test func i5_2_commentMentionsThatCouldNotBeRemovedFailTheClear() async throws {
        let database = try AppDatabase.inMemory()
        let done = Calls()
        var clearer = LiveBrowsingDataClearer(database: database, settle: {}, notices: NotificationCenter())
        clearer.clearCommentMentions = { false }
        clearer.cleared = { await MainActor.run { done.count += 1 } }
        await #expect(throws: LiveBrowsingDataClearer.CommentMentionsNotCleared.self) {
            try await clearer.clearHistoryAndData()
        }
        #expect(done.count == 0, "never reported done")
    }
}
