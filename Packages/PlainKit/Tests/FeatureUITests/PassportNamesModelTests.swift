import Foundation
@testable import Messages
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
        source.removals = [.success(()), .success(())]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(1)) // deleted meanwhile: the server's 204
        await model.remove(Self.row(2)) // hidden meanwhile: the server's 204 too
        #expect(model.rows.isEmpty)
        #expect(!model.removalFailed)
        #expect(model.value == "None")
    }

    /// Independent round 38, item 2: a removal answered "not found" (a server without the
    /// route) removed nothing: the row comes back and the failure shows.
    @Test func aRemovalAnsweredNotFoundBringsTheRowBack() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1)], count: 1))]
        source.removals = [.failure(.notFound)]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(1))
        #expect(model.rows == [Self.row(1)])
        #expect(model.removalFailed)
        #expect(model.value == "1")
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
        model.startFollowing()
        await model.refresh()
        #expect(source.reads.isEmpty, "nothing read before the phone is ready")
        source.canListNames = true
        await until { model.phase == .loaded }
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
        model.startFollowing()
        let removal = Task { await model.remove(Self.row(1)) }
        while source.removed.isEmpty { await Task.yield() }
        // Signed out: nothing of account A stays on screen.
        source.sessionAccountID = nil
        await until { model.phase == .loading }
        #expect(model.rows.isEmpty)
        #expect(model.value == nil)
        gate.release()
        await removal.value
        #expect(model.rows.isEmpty, "A's refused removal puts nothing back")
        #expect(!model.removalFailed)
        // Account B signs in: its own list.
        source.sessionAccountID = "account-b"
        await until { model.phase == .loaded }
        #expect(model.rows == [Self.row(7)])
        #expect(source.reads.last?.account == "account-b")
    }

    /// Codex round 34, item 3: account C signs in while B's first read is still out. B's answer
    /// is dropped and C's list is read.
    @Test func aSecondAccountChangeDuringARead() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(5)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(9)], count: 1)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        model.startFollowing()
        let gate = Gate()
        source.readGate = gate
        source.sessionAccountID = "account-b"
        await until { source.reads.count == 2 }
        source.sessionAccountID = "account-c"
        await until { source.reads.count == 3 }
        gate.release()
        await until { model.phase == .loaded && model.rows == [Self.row(9)] }
        #expect(model.rows == [Self.row(9)], "C's list, never B's")
        #expect(source.reads.map(\.account) == ["account-a", "account-b", "account-c"])
    }

    /// Codex round 34, item 1, and independent round 31, item 1: a reopen while a page request
    /// is out. Paging starts over with the new read; the old page's answer is dropped. Codex
    /// round 43, item 1: the list pages on by itself, with no second loadMore (the last row may
    /// be the same one, already on screen, so its onAppear never comes again).
    @Test func aReopenWhilePagingKeepsPagingAlive() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1", count: 3)),
            .success(CommentNamesPage(rows: [Self.row(2)], cursor: "old")),
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1b", count: 3)),
            .success(CommentNamesPage(rows: [Self.row(2), Self.row(3)], cursor: nil)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        let gate = Gate()
        source.readGate = gate
        let paging = Task { await model.loadMore() }
        await until { source.reads.count == 2 }
        await model.refresh()
        await until { model.rows.count == 3 }
        #expect(source.reads.map(\.cursor) == [nil, "c1", nil, "c1b"], "the page went on the new cursor by itself")
        gate.release()
        await paging.value
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)], "the old page's answer is dropped")
        #expect(!model.isPaging)
    }

    /// Independent round 31, item 2, and Codex round 34, item 2: a reread while a removal is
    /// out, both orders. A reread never brings the row back; the removal's outcome stands
    /// either way, and the count follows it once.
    @Test func aRereadDuringARemovalBothOrders() async {
        for refusalFirst in [false, true] {
            let source = Source()
            source.pages = [
                .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
                .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
                // The read once the removal settles: the server's own rows and count.
                .success(refusalFirst ? CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2) : CommentNamesPage(rows: [Self.row(2)], count: 1)),
            ]
            source.removals = [refusalFirst ? .failure(.offline) : .success(())]
            let removal = Gate(), reread = Gate()
            source.removalGates = [Self.row(1).commentID: removal]
            let model = PassportNamesModel(source: source)
            await model.load()
            let removing = Task { await model.remove(Self.row(1)) }
            await until { source.removed.count == 1 }
            source.readGate = reread
            let reading = Task { await model.refresh() }
            await until { source.reads.count == 2 }
            if refusalFirst {
                removal.release(); await removing.value
                reread.release(); await reading.value
                // Wait for the overlap's follow-up reread to settle in both orders (Codex round
                // 46, item 6).
                await until { source.reads.count == 3 && model.phase == .loaded && model.value == "2" }
            } else {
                reread.release(); await reading.value
                #expect(model.rows == [Self.row(2)], "the reread keeps the row out while it is removed")
                removal.release(); await removing.value
                await until { source.reads.count == 3 && model.phase == .loaded && model.value == "1" }
            }
            #expect(source.reads.count == 3)
            if refusalFirst {
                #expect(model.rows == [Self.row(1), Self.row(2)], "refused: back, once")
                #expect(model.value == "2")
                #expect(model.removalFailed)
            } else {
                #expect(model.rows == [Self.row(2)], "done: gone for good")
                #expect(model.value == "1")
                #expect(!model.removalFailed)
            }
        }
    }

    /// Codex round 35, item 1: paging asked while a refresh's first page is out waits for its
    /// cursor; it never pages on the old one.
    @Test func noPagingWhileARefreshIsOut() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "old", count: 3)),
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "new", count: 3)),
            .success(CommentNamesPage(rows: [Self.row(2), Self.row(3)], cursor: nil)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        let gate = Gate()
        source.readGate = gate
        let refreshing = Task { await model.refresh() }
        await until { source.reads.count == 2 }
        await model.loadMore()
        #expect(source.reads.count == 2, "no page on the old cursor")
        gate.release()
        await refreshing.value
        // Codex round 38, item 1: the page asked meanwhile goes on the new cursor by itself.
        await until { model.rows.count == 3 }
        #expect(source.reads.map(\.cursor) == [nil, nil, "new"])
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)])
    }

    /// Independent round 40, item 3 (design §1.4a, "Failed or offline"): a reread that fails says
    /// so over a list kept from before, an empty one ("None") included, and paging asked
    /// meanwhile waits for Try Again. Try Again reads the list anew.
    @Test func aFailedRereadSaysSoOverAKeptList() async {
        for empty in [false, true] {
            let source = Source()
            source.pages = [
                .success(empty ? CommentNamesPage(rows: [], count: 0) : CommentNamesPage(rows: [Self.row(1)], cursor: "c1", count: 2)),
                .failure(.offline),
                .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c2", count: 2)),
                .success(CommentNamesPage(rows: [Self.row(2)], cursor: nil)),
            ]
            let model = PassportNamesModel(source: source)
            await model.load()
            #expect(model.value == (empty ? "None" : "2"))
            let gate = Gate()
            source.readGate = gate
            let refreshing = Task { await model.refresh() }
            await until { source.reads.count == 2 }
            await model.loadMore()
            gate.release()
            await refreshing.value
            #expect(model.phase == .failed, "Couldn't load. (empty: \(empty))")
            #expect(model.value == nil, "no count it cannot vouch for (empty: \(empty))")
            for _ in 0..<20 { await Task.yield() }
            #expect(source.reads.count == 2, "no page asked on a failed read (empty: \(empty))")
            // Try Again; the list comes back on screen and its last row asks for the next page.
            await model.load()
            #expect(model.phase == .loaded)
            await model.loadMore()
            await until { model.rows.count == 2 }
            #expect(model.phase == .loaded)
            #expect(source.reads.map(\.cursor) == [nil, nil, nil, "c2"])
            #expect(model.value == "2")
        }
    }

    /// Codex round 35, item 2: the account changes and a refresh runs before the observer has.
    /// The read is the new account's, and the old rows are gone even when it fails.
    @Test func aRefreshAfterAnAccountChangeForgetsTheOldList() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
            .failure(.offline),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        source.sessionAccountID = "account-b"
        await model.refresh()
        #expect(model.rows.isEmpty, "nothing of account A")
        #expect(model.phase == .failed)
        #expect(model.value == nil)
        #expect(source.reads.last?.account == "account-b")
    }

    /// Codex round 35, item 3, and independent round 32: a removal from a later page while a
    /// reread is out. Once it settles the list is read again, so the count is the server's.
    @Test func aRemovalPastTheFirstPageDuringARereadKeepsTheCountTrue() async {
        for refused in [false, true] {
            let source = Source()
            source.pages = [
                .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1", count: 3)),
                .success(CommentNamesPage(rows: [Self.row(2), Self.row(3)], cursor: nil)),
                .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c2", count: 3)),
                .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c3", count: refused ? 3 : 2)),
            ]
            source.removals = [refused ? .failure(.offline) : .success(())]
            let gate = Gate()
            source.removalGates = [Self.row(3).commentID: gate]
            let model = PassportNamesModel(source: source)
            await model.load()
            await model.loadMore()
            let removing = Task { await model.remove(Self.row(3)) }
            await until { source.removed.count == 1 }
            await model.refresh()
            #expect(model.value == nil, "the count stays hidden while the removal is still out (Codex round 45, item 4)")
            gate.release()
            await removing.value
            await until { source.reads.count == 4 && model.phase == .loaded && model.value != nil }
            #expect(model.value == (refused ? "3" : "2"), "the server's count once it settled")
            #expect(model.removalFailed == refused)
            #expect(model.rows == [Self.row(1)])
        }
    }

    /// Codex round 36, item 1: a refused removal of the last loaded row while more pages wait
    /// comes back here (the next page starts past it), and the list pages on.
    @Test func aRefusedLastLoadedRowComesBack() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], cursor: "c1", count: 3)),
            .success(CommentNamesPage(rows: [Self.row(3)], cursor: nil)),
        ]
        source.removals = [.failure(.offline)]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(2))
        #expect(model.rows == [Self.row(1), Self.row(2)], "back, though no loaded row is older")
        #expect(model.value == "3")
        await model.loadMore()
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)])
    }

    /// Codex round 36, item 2: a removal that settles while a reread is out, both outcomes. The
    /// list is read again once the reread comes back, so the count is the server's.
    @Test func aRemovalSettlingDuringARereadKeepsTheCountTrue() async {
        for refused in [false, true] {
            let source = Source()
            source.pages = [
                .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
                .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
                .success(CommentNamesPage(rows: refused ? [Self.row(1), Self.row(2)] : [Self.row(2)], count: refused ? 2 : 1)),
            ]
            source.removals = [refused ? .failure(.offline) : .success(())]
            let model = PassportNamesModel(source: source)
            await model.load()
            let gate = Gate()
            source.readGate = gate
            let reading = Task { await model.refresh() }
            await until { source.reads.count == 2 }
            await model.remove(Self.row(1))
            gate.release()
            await reading.value
            await until { source.reads.count == 3 && model.phase == .loaded && model.value == (refused ? "2" : "1") }
            #expect(source.reads.count == 3, "read again after the overlap")
            #expect(model.value == (refused ? "2" : "1"))
            #expect(model.rows == (refused ? [Self.row(1), Self.row(2)] : [Self.row(2)]))
            #expect(model.removalFailed == refused)
        }
    }

    /// Codex round 34, item 4: a model nobody holds goes, following or not; nothing waits on it.
    @Test func aFollowingModelIsFreedWhenLetGo() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [], count: 0))]
        weak var gone: PassportNamesModel?
        do {
            let model = PassportNamesModel(source: source)
            model.startFollowing()
            await model.refresh()
            gone = model
        }
        await until { gone == nil }
        #expect(gone == nil)
    }

    /// Waits for `condition`, turn by turn (each turn lets the model's work go on).
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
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

    /// Codex round 44, item 2: a comment deleted and posted again under the same id shows in a
    /// fresh read started after the earlier removal settled (never hidden for the account's life).
    @Test func aCommentPostedAgainUnderARemovedIdShowsInAFreshRead() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.remove(Self.row(1))
        #expect(model.rows.isEmpty)
        #expect(model.value == "None")
        await model.refresh()
        #expect(model.rows == [Self.row(1)])
        #expect(model.value == "1")
    }

    /// Codex round 44, item 2: a read that started before a removal settled still hides that row
    /// when its answer arrives after the removal succeeded.
    @Test func aReadOutBeforeTheRemovalSettledStillHidesIt() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
            .success(CommentNamesPage(rows: [], count: 0)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        let reread = Gate(), followup = Gate()
        source.readGate = reread
        let reading = Task { await model.refresh() }
        await until { source.reads.count == 2 }
        await model.remove(Self.row(1))
        // Hold the follow-up reread that the overlap schedules, so we check the gated read's own rows.
        source.readGate = followup
        reread.release()
        await reading.value
        #expect(model.rows.isEmpty, "the read started before the removal settled still hides row 1")
        followup.release()
        await until { source.reads.count == 3 && model.value == "None" }
        #expect(model.rows.isEmpty)
    }

    /// Codex round 44, item 3: a refresh after a failed page clears `pagingFailed` but preserves
    /// the paging demand, so the refreshed first page pages on by itself without a manual loadMore.
    @Test func aRefreshAfterAFailedPagePagesOn() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1", count: 3)),
            .failure(.offline),
            .success(CommentNamesPage(rows: [Self.row(1)], cursor: "c1b", count: 3)),
            .success(CommentNamesPage(rows: [Self.row(2), Self.row(3)], cursor: nil)),
        ]
        let model = PassportNamesModel(source: source)
        await model.load()
        await model.loadMore()
        #expect(model.pagingFailed)
        await model.refresh()
        await until { model.rows.count == 3 }
        #expect(source.reads.map(\.cursor) == [nil, "c1", nil, "c1b"], "the page went on the new cursor by itself")
        #expect(model.rows == [Self.row(1), Self.row(2), Self.row(3)])
        #expect(!model.pagingFailed)
        #expect(!model.isPaging)
    }

    /// Codex round 45, item 4: while a removal is still out when a first page lands, the count
    /// stays hidden (nil) instead of showing "None" beside a row; once the removal settles, the
    /// reread sets the real count.
    @Test func aFirstPageWithARemovalOutShowsNoCountUntilItSettles() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
            .success(CommentNamesPage(rows: [Self.row(2)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(2)], count: 1)),
        ]
        source.removals = [.success(())]
        let gate = Gate()
        source.removalGates = [Self.row(1).commentID: gate]
        let model = PassportNamesModel(source: source)
        await model.load()
        #expect(model.rows == [Self.row(1), Self.row(2)])
        #expect(model.value == "2")
        let removing = Task { await model.remove(Self.row(1)) }
        await until { source.removed.count == 1 }
        await model.refresh()
        #expect(model.rows == [Self.row(2)])
        #expect(model.value == nil, "count hidden while the removal is still out")
        gate.release()
        await removing.value
        await until { source.reads.count == 3 && model.value == "1" }
        #expect(model.value == "1")
        #expect(model.rows == [Self.row(2)])
    }

    /// Codex round 46, item 4: a banned account with a session account id can still list and
    /// remove its name even when the ban's rule lookup failed (`bannedRule == nil`).
    @Test func aBannedSessionWithNoRuleCanListNames() async {
        let service = MessagesService.preview(signedIn: false)
        while service.account != .signedOut {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = service.account
                } onChange: {
                    done.resume()
                }
            }
        }
        #expect(!service.canListNames)
        service.apply(.account(.banned))
        service.apply(.bannedRule(nil))
        #expect(!service.canListNames, "no session account id")
        service.apply(.sessionAccountID("00000000-0000-7000-8000-000000000001"))
        #expect(service.bannedRule == nil)
        #expect(service.canListNames)
    }

    /// Codex round 51, item 7: the displayed count is suppressed from the moment a removal starts,
    /// including before any refresh, so swiping Remove My Name on the last row never exposes
    /// "None" while a removal is still in flight.
    @Test func row_c51_7_displayedCountSuppressedImmediatelyWhenRemovalStarts() async {
        let source = Source()
        source.pages = [.success(CommentNamesPage(rows: [Self.row(1)], count: 1))]
        source.removals = [.failure(.offline), .success(())]
        let refusedGate = Gate()
        source.removalGates = [Self.row(1).commentID: refusedGate]

        let model = PassportNamesModel(source: source)
        await model.load()
        #expect(model.value == "1")

        // Start a held removal on the last row without triggering any refresh.
        let refused = Task { await model.remove(Self.row(1)) }
        await until { source.removed.count == 1 }
        #expect(model.rows.isEmpty)
        #expect(model.value == nil, "count suppressed immediately while removal is outstanding")

        // When refused, the row and count return without ever showing "None".
        refusedGate.release()
        await refused.value
        #expect(model.rows == [Self.row(1)])
        #expect(model.value == "1")
        #expect(model.removalFailed)

        // When accepted, the count stays suppressed while held and becomes "None" only once settled.
        let acceptedGate = Gate()
        source.removalGates = [Self.row(1).commentID: acceptedGate]
        let accepted = Task { await model.remove(Self.row(1)) }
        await until { source.removed.count == 2 }
        #expect(model.value == nil, "count suppressed while accepted removal is in flight")
        acceptedGate.release()
        await accepted.value
        #expect(model.rows.isEmpty)
        #expect(model.value == "None")
    }

    #if os(iOS)
    /// Independent round 45, item 3: opening Passport for the first time runs one first-page read
    /// (started by `startFollowing()`), and opening it again after it has loaded or failed refreshes.
    @Test func firstPassportOpenReadsOnceAndSecondOpenRefreshes() async {
        let source = Source()
        source.pages = [
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
            .success(CommentNamesPage(rows: [Self.row(1), Self.row(2)], count: 2)),
        ]
        let first = MessagesSafety.namesEntry(messages: source, openComment: { _ in })
        await until { source.reads.count == 1 && first.value?() == "1" }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(source.reads.count == 1, "first open performs exactly one first-page read")
        #expect(source.reads.map(\.cursor) == [nil])

        let second = MessagesSafety.namesEntry(messages: source, openComment: { _ in })
        await until { source.reads.count == 2 && second.value?() == "2" }
        #expect(source.reads.count == 2, "a second open refreshes after loaded")
        #expect(source.reads.map(\.cursor) == [nil, nil])

        // A failed first open also does one read, and the next open retries.
        let failing = Source()
        failing.pages = [
            .failure(.offline),
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
        ]
        _ = MessagesSafety.namesEntry(messages: failing, openComment: { _ in })
        let failingModel = PassportNamesModel.shared(for: failing)
        await until { failing.reads.count == 1 && failingModel.phase == .failed }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(failing.reads.count == 1, "failed first open performs one read")

        let retry = MessagesSafety.namesEntry(messages: failing, openComment: { _ in })
        await until { failing.reads.count == 2 && retry.value?() == "1" }
        #expect(failing.reads.count == 2, "reopening after a failure refreshes")
    }

    /// Codex round 49, item 5: opening Passport against an older server that returns 404 leaves
    /// the row hidden (`.unavailable`), and reopening Passport after the server gains the endpoint
    /// refreshes and shows the row.
    @Test func row_c49_5_reopeningAfterUnavailableShowsTheRowWhenEndpointAppears() async {
        let source = Source()
        source.pages = [
            .failure(.notFound),
            .success(CommentNamesPage(rows: [Self.row(1)], count: 1)),
        ]
        let first = MessagesSafety.namesEntry(messages: source, openComment: { _ in })
        let model = PassportNamesModel.shared(for: source)
        await until { source.reads.count == 1 && model.phase == .unavailable }
        #expect(first.isShown?() == false, "404 hides the row while the endpoint is unavailable")
        #expect(first.value?() == nil)

        // The server now serves the endpoint: reopening Passport refreshes from `.unavailable` and
        // shows the row.
        let reopened = MessagesSafety.namesEntry(messages: source, openComment: { _ in })
        await until { source.reads.count == 2 && model.phase == .loaded }
        #expect(source.reads.count == 2)
        #expect(reopened.isShown?() == true, "reopening once the endpoint is present shows the row")
        #expect(reopened.value?() == "1")
    }
    #endif
}
