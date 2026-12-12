import Foundation
import Messages
import Observation
import MessagesCore
import Testing
@testable import FeatureUI

/// Passport > Your Name in Comments (docs/research/comment-mentions-design.md §1.4a): the model's
/// states, paging and removals against a scripted source.
@MainActor
@Suite struct PassportNamesModelTests {
    /// Messages, scripted: each read and removal answers from a queue, and can be held.
    @MainActor @Observable final class Source: CommentNamesSource {
        var sessionAccountID: String? = "account-a"
        var canListNames = true
        /// Holds a removal of that comment until opened.
        @ObservationIgnored var removalGates: [UUID: Gate] = [:]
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
            let answer: Result<Void, CommentsError> = removals.isEmpty ? .success(()) : removals.removeFirst()
            if let gate = removalGates[id] { await gate.wait() }
            try answer.get()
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

    /// Codex code round 33, item 3: two refused removals out at once came back in the wrong
    /// order. Each comes back in the list's own order, whatever order the refusals arrive in.
    @Test func refusedRemovalsComeBackInTheListsOrder() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1), Self.row(2), Self.row(3)], count: 3))]
        source.removals = [.failure(.offline), .failure(.offline)]
        let a = Gate(), b = Gate()
        source.removalGates = [Self.row(1).commentID: a, Self.row(2).commentID: b]
        let model = PassportNamesModel(source: source)
        await model.load()
        let first = Task { await model.remove(Self.row(1)) }
        let second = Task { await model.remove(Self.row(2)) }
        while source.removed.count < 2 { await Task.yield() }
        #expect(model.rows == [Self.row(3)])
        a.release()
        await first.value
        b.release()
        await second.value
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)], "newest first, as listed")
        #expect(model.value == "3")
    }

    /// Codex code round 33, item 2: every loaded row removed while more pages wait is not an
    /// empty list; after a failed page it offers Try Again, not the empty state.
    @Test func removingEveryLoadedRowWithMoreToComeIsNotEmpty() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1", count: 2)),
            .failure(.offline),
            .success(CommentNamesPage(rows: [Self.row(2)], cursor: nil)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(1))
        #expect(model.rows.isEmpty)
        #expect(model.hasMore)
        #expect(!model.isEmpty, "more to load: not the empty state")
        await model.loadMore()
        #expect(model.pagingFailed)
        #expect(!model.isEmpty, "Try Again, not the empty state")
        await model.loadMore()
        #expect(model.rows == [Self.row(2)])
        #expect(!model.hasMore)
        await model.remove(Self.row(2))
        #expect(model.isEmpty, "now it is empty")
        #expect(model.value == "None")
    }

    /// Codex code round 33, item 4: the row waits for a ready phone (or a ban), then reads once.
    @Test func theListWaitsForAReadyPhoneThenLoads() async {
        let source = Source()
        source.canListNames = false
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1)], count: 1))]
        let model = PassportNamesModel(source: source)
        #expect(!model.isAvailable, "no row while the phone sets up")
        let waiting = Task { await model.loadWhenReady() }
        for _ in 0..<5 { await Task.yield() }
        #expect(source.reads.isEmpty, "nothing read before the phone is ready")
        source.canListNames = true
        await waiting.value
        #expect(model.isAvailable)
        #expect(model.value == "1")
        #expect(source.reads.count == 1)
    }

    /// Independent round 30, item 1: the account changes while the list is open (a Sign Out, an
    /// account deleted on another phone, another account). The old rows go at once; a removal
    /// refused afterwards puts nothing back; the new account's list is read.
    @Test func anAccountChangeClearsTheListAndReadsTheNewOnes() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
            .success(CommentNamesPage(rows: [Self.row(7)], count: 1)),
        ]
        source.removals = [.failure(.offline)]
        let gate = Gate()
        source.removalGates = [Self.row(1).commentID: gate]
        let model = PassportNamesModel(source: source)
        await model.load()
        let follow = Task { await PassportNamesModel.followAccount(of: source) { model } }
        let removal = Task { await model.remove(Self.row(1)) }
        while source.removed.isEmpty { await Task.yield() }
        // Signed out: nothing of account A stays on screen.
        source.sessionAccountID = nil
        while model.phase != .loading { await Task.yield() }
        #expect(model.rows.isEmpty)
        #expect(model.value == nil)
        gate.release()
        await removal.value
        #expect(model.rows.isEmpty, "A's refused removal puts nothing back")
        #expect(!model.removalFailed)
        // Account B signs in: its own list.
        source.sessionAccountID = "account-b"
        while model.phase != .loaded { await Task.yield() }
        #expect(model.rows == [Self.row(7)])
        #expect(source.reads.last?.account == "account-b")
        follow.cancel()
        source.sessionAccountID = "account-c" // wakes the loop to see the cancel
        await follow.value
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
