import Foundation
import Messages
import MessagesCore
import Testing
@testable import FeatureUI

/// Passport > Your Name in Comments (docs/research/comment-mentions-design.md §1.4a): the model's
/// states, paging and removals against a scripted source.
@MainActor
@Suite struct PassportNamesModelTests {
    /// Messages, scripted: each read and removal answers from a queue, and can be held.
    @MainActor final class Source: CommentNamesSource {
        var sessionAccountID: String? = "account-a"
        var pages: [Result<CommentNamesPage, CommentsError>] = []
        var removals: [Result<Void, CommentsError>] = []
        /// What each call was given: the cursor, and the account it was bound to.
        private(set) var reads: [(cursor: String?, account: String?)] = []
        private(set) var removed: [(id: UUID, account: String?)] = []
        /// Holds the next read until opened.
        var readGate: Gate?

        func namesInComments(cursor: String?, as account: String?) async throws(CommentsError) -> CommentNamesPage {
            reads.append((cursor, account))
            // The answer is the call's own, taken when it is made; the gate only delays it.
            let answer: Result<CommentNamesPage, CommentsError> = pages.isEmpty ? .failure(.server) : pages.removeFirst()
            if let gate = readGate { readGate = nil; await gate.wait() }
            return try answer.get()
        }

        func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError) {
            removed.append((id, account))
            guard !removals.isEmpty else { return }
            try removals.removeFirst().get()
        }
    }

    @MainActor final class Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private static func row(_ n: Int, host: String = "nytimes.com") -> CommentNameRow {
        CommentNameRow(
            commentID: UUID(uuidString: String(format: "00000000-0000-7000-8000-%012d", n))!, host: host, authorHandle: "ana",
            createdAt: Date(timeIntervalSince1970: Double(1_000_000 - n))
        )
    }

    @Test func loadsTheFirstPageAsTheSignedInAccount() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], cursor: nil, count: 2))]
        let model = PassportNamesModel(source: source)
        #expect(model.phase == .loading)
        #expect(model.value == nil, "blank while it loads")
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.rows == [Self.row(1), Self.row(2)])
        #expect(model.value == "2")
        #expect(source.reads.first?.account == "account-a")
        #expect(model.isAvailable)
    }

    @Test func emptyIsNone() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [], count: 0))]
        let model = PassportNamesModel(source: source)
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.rows.isEmpty)
        #expect(model.value == "None")
    }

    @Test func aFailedReadSaysSoAndTryAgainLoads() async {
        let source = Source()
        source.pages = [.failure(.offline), .success(CommentNamesPage(rows: [Self.row(1)], count: 1))]
        let model = PassportNamesModel(source: source)
        await model.load()
        #expect(model.phase == .failed)
        #expect(model.value == nil)
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.rows == [Self.row(1)])
    }

    /// A server without the list (an older one answers 404): no row in the Passport.
    @Test func aServerWithoutTheListHidesTheRow() async {
        let source = Source()
        source.pages = [.failure(.notFound)]
        let model = PassportNamesModel(source: source)
        await model.load()
        #expect(model.phase == .unavailable)
        #expect(!model.isAvailable)
    }

    @Test func pagesLoadInOrderOnceAtATimeAsTheSameAccount() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], cursor: "c1", count: 4)),
            .success(CommentNamesPage(rows: [Self.row(2), Self.row(3)], cursor: "c2")),
            .success(CommentNamesPage(rows: [Self.row(4)], cursor: nil)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        // The account changes on the phone after the list opened: its pages stay bound to the
        // account that opened it (the engine refuses them for another).
        source.sessionAccountID = "account-b"
        let gate = Gate()
        source.readGate = gate
        let first = Task { await model.loadMore() }
        while source.reads.count < 2 { await Task.yield() }
        #expect(model.isPaging)
        await model.loadMore() // a second while one is out: nothing
        #expect(source.reads.count == 2)
        gate.release()
        await first.value
        #expect(!model.isPaging)
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)], "a row already shown is not listed twice")
        await model.loadMore()
        #expect(model.rows.map(\.id) == (1...4).map { Self.row($0).id })
        await model.loadMore() // no cursor: the end
        #expect(source.reads.map(\.cursor) == [nil, "c1", "c2"])
        #expect(source.reads.allSatisfy { $0.account == "account-a" })
        #expect(model.value == "4", "the count is the first page's")
    }

    @Test func aFailedPageOffersTryAgainAndKeepsTheRows() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1", count: 2)),
            .failure(.offline),
            .success(CommentNamesPage(rows: [Self.row(2)], cursor: nil)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.loadMore()
        #expect(model.pagingFailed)
        #expect(model.rows == [Self.row(1)])
        await model.loadMore()
        #expect(!model.pagingFailed)
        #expect(model.rows == [Self.row(1), Self.row(2)])
    }

    @Test func removeMyNameTakesTheRowAtOnceAsTheListsAccount() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2))]
        let model = PassportNamesModel(source: source)
        await model.load()
        source.sessionAccountID = "account-b"
        await model.remove(Self.row(1))
        #expect(model.rows == [Self.row(2)])
        #expect(model.value == "1")
        #expect(!model.removalFailed)
        #expect(source.removed.map(\.id) == [Self.row(1).commentID])
        #expect(source.removed.first?.account == "account-a")
        await model.remove(Self.row(2))
        #expect(model.value == "None")
    }

    @Test func aRefusedRemovalBringsTheRowBackAndSaysSo() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1), Self.row(2), Self.row(3)], count: 3))]
        source.removals = [.failure(.offline)]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(2))
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)], "back in its place")
        #expect(model.value == "3")
        #expect(model.removalFailed)
    }

    /// Lead, 2026-12-11: a removal of a name whose comment was deleted or hidden between the
    /// list's load and the swipe ends with the row gone and no error. The server answers a
    /// removal the same for every comment; a "not found" from anywhere on the way counts too.
    @Test func aRemovalOfACommentGoneSinceTheLoadEndsWithTheRowGoneAndNoError() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2))]
        source.removals = [.success(()), .failure(.notFound)]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(1)) // deleted meanwhile: the server's 204
        await model.remove(Self.row(2)) // hidden meanwhile, answered as not found
        #expect(model.rows.isEmpty)
        #expect(!model.removalFailed)
        #expect(model.value == "None")
    }

    @Test func aTapOpensTheCommentAtTheSitesRoot() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1, host: "example.com")], count: 1))]
        let model = PassportNamesModel(source: source)
        var opened: [CommentMentionTarget] = []
        model.onOpen = { opened.append($0) }
        await model.load()
        model.open(Self.row(1, host: "example.com"))
        #expect(opened == [CommentMentionTarget(host: "example.com", comment: Self.row(1).commentID, page: nil)])
    }

    /// A Try Again while an earlier read is out: the earlier answer is stale and not shown.
    @Test func aStaleFirstReadIsNotShown() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(9)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
        ]
        let gate = Gate()
        source.readGate = gate
        let model = PassportNamesModel(source: source)
        let stale = Task { await model.load() }
        while source.reads.isEmpty { await Task.yield() }
        await model.load()
        gate.release()
        await stale.value
        #expect(model.rows == [Self.row(1)])
    }
}
