import Foundation
@testable import ShellUI
@testable import Storage
import Testing

/// Clear History and Data takes Messages' comment mentions with it (docs/research/
/// comment-mentions-design.md §2.2 step 4, §1.4; edge cases 46 and 51f): the delivery rows, the
/// take-backs and the Remove My Name marks. The engine's own side is
/// `CommentMentionsEngineTests.test46_test52h…` and `test51f…`.
@MainActor struct CommentMentionsClearTests {
    @MainActor final class Calls {
        var count = 0
    }

    @Test func test46_test51f_clearHistoryAndDataClearsTheCommentMentions() async throws {
        let database = try AppDatabase.inMemory()
        let calls = Calls()
        var clearer = LiveBrowsingDataClearer(database: database, settle: {})
        clearer.clearCommentMentions = { calls.count += 1 }
        try await clearer.clearHistoryAndData()
        #expect(calls.count == 1)
    }
}
