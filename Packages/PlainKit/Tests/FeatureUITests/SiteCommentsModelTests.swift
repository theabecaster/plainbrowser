#if os(iOS)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
import Messages
import MessagesCore
import Testing

/// The Site Comments sheet's model on a scripted client (docs/research/site-comments.md,
/// sections 7, 8 and 11): what it asks the client for, and what it does with each answer.
@MainActor @Suite struct SiteCommentsModelTests {
    /// Holds a scripted read until opened.
    actor ReadGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// Captures retry backoff sleeps one step at a time without fixed sleeps.
    actor RetrySleeper {
        private var recorded: [Duration] = []
        private var active: (id: UUID, continuation: CheckedContinuation<Void, Never>)?
        private var cancelledIDs: Set<UUID> = []
        private var waiters: [(step: Int, continuation: CheckedContinuation<Void, Never>)] = []

        var durations: [Duration] { recorded }

        func park(_ duration: Duration) async {
            let id = UUID()
            await withTaskCancellationHandler {
                await self.park(id: id, duration: duration)
            } onCancel: {
                Task { await self.cancel(id: id) }
            }
        }

        private func park(id: UUID, duration: Duration) async {
            recorded.append(duration)
            let count = recorded.count
            if cancelledIDs.remove(id) != nil || Task.isCancelled {
                notifyWaiters(count: count)
                return
            }
            await withCheckedContinuation { continuation in
                active = (id, continuation)
                notifyWaiters(count: count)
            }
        }

        private func notifyWaiters(count: Int) {
            let ready = waiters.filter { count >= $0.step }
            waiters.removeAll { count >= $0.step }
            for waiter in ready { waiter.continuation.resume() }
        }

        private func cancel(id: UUID) {
            if active?.id == id {
                active?.continuation.resume()
                active = nil
            } else {
                cancelledIDs.insert(id)
            }
        }

        func waitUntilSleeping(step: Int) async {
            if recorded.count >= step { return }
            await withCheckedContinuation { continuation in
                if recorded.count >= step {
                    continuation.resume()
                } else {
                    waiters.append((step, continuation))
                }
            }
        }

        func resumeOne() {
            active?.continuation.resume()
            active = nil
        }
    }

    /// Answers from closures, and keeps what it was asked.
    final class Client: SiteCommentsClient, @unchecked Sendable {
        struct Post: Equatable {
            let id: UUID
            let parent: UUID?
            let replyTo: String?
            let body: String
        }

        private let lock = NSLock()
        private var _reads: [String?] = []
        private var _replies: [String?] = []
        private var _posts: [Post] = []
        private var _readStarted: ReadGate?
        private var _readHold: ReadGate?
        private var _postStarted: ReadGate?
        private var _postHold: ReadGate?
        private var _likeStarted: ReadGate?
        private var _likeHold: ReadGate?
        private var _deleteWindowStarted: ReadGate?
        private var _deleteWindowHold: ReadGate?
        private var _readHolds: [(cursor: String?, anyCursor: Bool, started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)] = []
        private var _replyHolds: [(parent: UUID, cursor: String?, started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)] = []
        private var _oneHolds: [UUID: [(started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)]] = [:]
        private var _nextIDs: [UUID] = []
        private var _pages: [String?: SiteCommentsPage] = [:]
        private var _replyPages: [String?: SiteCommentsPage] = [:]
        private var _repliesByParent: [UUID: [String?: SiteCommentsPage]] = [:]
        private var _repliesGone: Set<UUID> = []
        private var _readError: SiteCommentsReadError?
        private var _replyError: SiteCommentsActionError?
        var pages: [String?: SiteCommentsPage] {
            get { lock.withLock { _pages } }
            set { lock.withLock { _pages = newValue } }
        }
        var replyPages: [String?: SiteCommentsPage] {
            get { lock.withLock { _replyPages } }
            set { lock.withLock { _replyPages = newValue } }
        }
        var repliesByParent: [UUID: [String?: SiteCommentsPage]] {
            get { lock.withLock { _repliesByParent } }
            set { lock.withLock { _repliesByParent = newValue } }
        }
        var repliesGone: Set<UUID> {
            get { lock.withLock { _repliesGone } }
            set { lock.withLock { _repliesGone = newValue } }
        }
        var readError: SiteCommentsReadError? {
            get { lock.withLock { _readError } }
            set { lock.withLock { _readError = newValue } }
        }
        var replyError: SiteCommentsActionError? {
            get { lock.withLock { _replyError } }
            set { lock.withLock { _replyError = newValue } }
        }
        var postFailure: SiteCommentsPostFailure?
        var storeBeforePostFailure = false
        var storedMentionsForNextPost: [SiteCommentMention]?
        var likeFailure: SiteCommentsActionError?
        var deleteWithinWindowOutcome: SiteCommentDeleteOutcome = .outsideWindow
        var removeMyNameSucceeds = false
        private var _likes: [Bool] = []
        var likes: [Bool] { lock.withLock { _likes } }
        /// A like's answer waits for this many milliseconds.
        var likeDelay = 0
        var oneError: SiteCommentsReadError?
        private var _oneReads = 0
        /// How many times `one` was asked.
        var oneReads: Int { lock.withLock { _oneReads } }
        /// What `one` finds: a comment not on the first page, with its parent for a reply.
        var oneFound: (comment: SiteComment, parent: SiteComment?)?
        private var _stored: [UUID: (comment: SiteComment, parent: SiteComment?)] = [:]
        /// Comments currently on the server, answered by `one(_:host:)`.
        var stored: [UUID: (comment: SiteComment, parent: SiteComment?)] {
            get { lock.withLock { _stored } }
            set { lock.withLock { _stored = newValue } }
        }
        /// A read with this cursor answers that the host is off.
        var offCursor: String?
        var postDelay = 0
        var readStarted: ReadGate? {
            get { lock.withLock { _readStarted } }
            set { lock.withLock { _readStarted = newValue } }
        }
        var readHold: ReadGate? {
            get { lock.withLock { _readHold } }
            set { lock.withLock { _readHold = newValue } }
        }
        var postStarted: ReadGate? {
            get { lock.withLock { _postStarted } }
            set { lock.withLock { _postStarted = newValue } }
        }
        var postHold: ReadGate? {
            get { lock.withLock { _postHold } }
            set { lock.withLock { _postHold = newValue } }
        }
        var likeStarted: ReadGate? {
            get { lock.withLock { _likeStarted } }
            set { lock.withLock { _likeStarted = newValue } }
        }
        var likeHold: ReadGate? {
            get { lock.withLock { _likeHold } }
            set { lock.withLock { _likeHold = newValue } }
        }
        var deleteWindowStarted: ReadGate? {
            get { lock.withLock { _deleteWindowStarted } }
            set { lock.withLock { _deleteWindowStarted = newValue } }
        }
        var deleteWindowHold: ReadGate? {
            get { lock.withLock { _deleteWindowHold } }
            set { lock.withLock { _deleteWindowHold = newValue } }
        }

        func enqueueID(_ id: UUID) { lock.withLock { _nextIDs.append(id) } }

        func holdNextRead(cursor: String? = nil, anyCursor: Bool = false, started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool = true) {
            lock.withLock { _readHolds.append((cursor, anyCursor, started, hold, snapshotBeforeHold)) }
        }

        func holdNextReply(parent: UUID, cursor: String? = nil, started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool = true) {
            lock.withLock { _replyHolds.append((parent, cursor, started, hold, snapshotBeforeHold)) }
        }

        func holdNextOne(_ id: UUID, started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool = false) {
            lock.withLock { _oneHolds[id, default: []].append((started, hold, snapshotBeforeHold)) }
        }

        var reads: [String?] { lock.withLock { _reads } }
        var replyReads: [String?] { lock.withLock { _replies } }
        var posts: [Post] { lock.withLock { _posts } }

        func makeID() -> UUID {
            lock.withLock { _nextIDs.isEmpty ? UUID() : _nextIDs.removeFirst() }
        }

        func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
            let (queued, started, hold, preSnapshot, preErr) = lock.withLock {
                () -> ((started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)?, ReadGate?, ReadGate?, SiteCommentsPage?, SiteCommentsReadError?) in
                _reads.append(cursor)
                var q: (started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)?
                if let index = _readHolds.firstIndex(where: { $0.anyCursor || $0.cursor == cursor }) {
                    let item = _readHolds.remove(at: index)
                    q = (item.started, item.hold, item.snapshotBeforeHold)
                }
                let err: SiteCommentsReadError? = (offCursor != nil && cursor == offCursor) ? .off(.host) : _readError
                return (q, _readStarted, _readHold, _pages[cursor], err)
            }
            if let queued {
                await queued.started.open()
                await queued.hold.wait()
                if queued.snapshotBeforeHold {
                    if let preErr { throw preErr }
                    guard let preSnapshot else { throw .failed(.server) }
                    return preSnapshot
                }
            } else {
                if let started { await started.open() }
                if let hold {
                    await hold.wait()
                    if let preErr { throw preErr }
                    guard let preSnapshot else { throw .failed(.server) }
                    return preSnapshot
                }
            }
            if let offCursor, cursor == offCursor { throw .off(.host) }
            if let err = readError { throw err }
            guard let page = pages[cursor] else { throw .failed(.server) }
            return page
        }

        func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
            let (queued, preGone, preErr, preSnapshot) = lock.withLock {
                () -> ((started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)?, Bool, SiteCommentsActionError?, SiteCommentsPage?) in
                _replies.append(cursor)
                var q: (started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)?
                if let index = _replyHolds.firstIndex(where: { $0.parent == parent && $0.cursor == cursor }) {
                    let item = _replyHolds.remove(at: index)
                    q = (item.started, item.hold, item.snapshotBeforeHold)
                }
                let snap = _repliesByParent[parent]?[cursor] ?? _replyPages[cursor]
                return (q, _repliesGone.contains(parent), _replyError, snap)
            }
            if let queued {
                await queued.started.open()
                await queued.hold.wait()
                if queued.snapshotBeforeHold {
                    if let preErr { throw preErr }
                    if preGone { throw .changed(.gone) }
                    guard let preSnapshot else { throw .server }
                    return preSnapshot
                }
            }
            if let err = replyError { throw err }
            if repliesGone.contains(parent) { throw .changed(.gone) }
            guard let page = repliesByParent[parent]?[cursor] ?? replyPages[cursor] else { throw .server }
            return page
        }

        private func storeOnServerLocked(_ stored: SiteComment, parent: UUID?) {
            let parentComment = parent.flatMap { id in _pages.values.flatMap(\.comments).first { $0.id == id } }
            _stored[stored.id] = (stored, parentComment)
            if let parent {
                var byParent = _repliesByParent[parent] ?? _replyPages
                if !byParent.values.flatMap(\.comments).contains(where: { $0.id == stored.id }) {
                    var tail: String? = nil
                    var visited: Set<String> = []
                    while let next = byParent[tail]?.next, visited.insert(next).inserted, byParent[next] != nil {
                        tail = next
                    }
                    var lastPage = byParent[tail] ?? SiteCommentsPage(comments: [])
                    if lastPage.comments.count >= 20 {
                        let nextCursor = "tail-\(byParent.count)"
                        lastPage.next = nextCursor
                        byParent[tail] = lastPage
                        byParent[nextCursor] = SiteCommentsPage(comments: [stored], next: nil)
                    } else {
                        lastPage.comments.append(stored)
                        byParent[tail] = lastPage
                    }
                    _repliesByParent[parent] = byParent
                    for key in _pages.keys {
                        if let idx = _pages[key]?.comments.firstIndex(where: { $0.id == parent }) {
                            _pages[key]?.comments[idx].replyCount += 1
                        }
                    }
                }
            } else {
                var first = _pages[nil] ?? SiteCommentsPage(comments: [])
                if !first.comments.contains(where: { $0.id == stored.id }) {
                    first.comments.insert(stored, at: 0)
                    _pages[nil] = first
                }
            }
        }

        private func deleteOnServerLocked(_ id: UUID) {
            for key in _pages.keys {
                if let idx = _pages[key]?.comments.firstIndex(where: { $0.id == id }) {
                    var comment = _pages[key]!.comments[idx]
                    if comment.replyCount > 0 {
                        comment.state = .deleted
                        comment.authorID = nil
                        comment.handle = nil
                        comment.body = ""
                        comment.isOwn = false
                        comment.isLiked = false
                        comment.likeCount = 0
                        comment.mentions = []
                        _pages[key]!.comments[idx] = comment
                        _stored[id] = (comment, nil)
                    } else {
                        _pages[key]!.comments.remove(at: idx)
                        _stored[id] = nil
                    }
                }
            }
        }

        func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
            let (started, hold) = lock.withLock {
                _posts.append(Post(id: comment.id, parent: parent, replyTo: replyTo, body: comment.body))
                return (_postStarted, _postHold)
            }
            if let started { await started.open() }
            if let hold { await hold.wait() }
            if postDelay > 0 { try? await Task.sleep(for: .milliseconds(postDelay)) }
            var stored = comment
            stored.isPending = false
            if let mentions = lock.withLock({ let m = storedMentionsForNextPost; storedMentionsForNextPost = nil; return m }) {
                stored.mentions = mentions
            }
            if let postFailure {
                if storeBeforePostFailure { lock.withLock { storeOnServerLocked(stored, parent: parent) } }
                throw postFailure
            }
            lock.withLock { storeOnServerLocked(stored, parent: parent) }
            return stored
        }

        func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) {
            let (started, hold) = lock.withLock {
                _likes.append(liked)
                return (_likeStarted, _likeHold)
            }
            if let started { await started.open() }
            if let hold { await hold.wait() }
            if likeDelay > 0 { try? await Task.sleep(for: .milliseconds(likeDelay)) }
            if let likeFailure { throw likeFailure }
            let count = liked ? 1 : 0
            lock.withLock {
                for key in _pages.keys {
                    if let idx = _pages[key]?.comments.firstIndex(where: { $0.id == comment }) {
                        _pages[key]!.comments[idx].isLiked = liked
                        _pages[key]!.comments[idx].likeCount = count
                    }
                }
                for parent in _repliesByParent.keys {
                    for key in _repliesByParent[parent]!.keys {
                        if let idx = _repliesByParent[parent]![key]?.comments.firstIndex(where: { $0.id == comment }) {
                            _repliesByParent[parent]![key]!.comments[idx].isLiked = liked
                            _repliesByParent[parent]![key]!.comments[idx].likeCount = count
                        }
                    }
                }
            }
            return (liked, count)
        }

        func delete(_ comment: UUID) async throws(SiteCommentsActionError) {
            lock.withLock { deleteOnServerLocked(comment) }
        }
        func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome {
            let (started, hold) = lock.withLock { (_deleteWindowStarted, _deleteWindowHold) }
            if let started { await started.open() }
            if let hold { await hold.wait() }
            let outcome = deleteWithinWindowOutcome
            if outcome == .deleted { lock.withLock { deleteOnServerLocked(comment) } }
            return outcome
        }
        func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
            guard removeMyNameSucceeds else { throw .server }
            lock.withLock {
                for key in _pages.keys {
                    if let idx = _pages[key]?.comments.firstIndex(where: { $0.id == comment }) {
                        _pages[key]!.comments[idx].mentions.removeAll { $0.accountID.lowercased() == "me" }
                    }
                }
                if var entry = _stored[comment] {
                    entry.comment.mentions.removeAll { $0.accountID.lowercased() == "me" }
                    _stored[comment] = entry
                }
            }
        }
        func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {}

        func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
            let gate = lock.withLock { () -> (started: ReadGate, hold: ReadGate, snapshotBeforeHold: Bool)? in
                _oneReads += 1
                guard var queue = _oneHolds[comment], !queue.isEmpty else { return nil }
                let first = queue.removeFirst()
                _oneHolds[comment] = queue
                return first
            }
            // Match production `/one` (`server/internal/comments/read.go:343-345`): return nil for
            // a non-visible top-level root, including deleted roots with replies (Codex round 51,
            // item 1).
            func lookup() throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
                if let oneError { throw oneError }
                if let found = lock.withLock({ _stored[comment] }) {
                    return found.parent == nil && found.comment.state != .visible ? nil : found
                }
                if let oneFound {
                    if oneFound.comment.id == comment {
                        return oneFound.parent == nil && oneFound.comment.state != .visible ? nil : oneFound
                    }
                    if let parent = oneFound.parent, parent.id == comment {
                        return parent.state == .visible ? (parent, nil) : nil
                    }
                }
                return nil
            }
            if let gate, gate.snapshotBeforeHold {
                let snapshot = try lookup()
                await gate.started.open()
                await gate.hold.wait()
                return snapshot
            }
            if let gate {
                await gate.started.open()
                await gate.hold.wait()
            }
            return try lookup()
        }
    }

    private let ana = SiteComment(authorID: "a", handle: "ana", body: "first", created: Date(), replyCount: 1)
    private let leo = SiteComment(authorID: "l", handle: "leo", body: "a reply", created: Date())
    private let sam = SiteComment(authorID: "s", handle: "sam", body: "second", created: Date())

    private func model(_ client: Client, account: SiteCommentsAccount = .signedIn(handle: "me", hasConversations: false), openAt: UUID? = nil) -> SiteCommentsModel {
        SiteCommentsModel(host: "nytimes.com", account: account, client: client, openAt: openAt)
    }

    private func until(sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        if !condition() { Issue.record("Timed out waiting for condition", sourceLocation: sourceLocation) }
    }

    @Test func pagesAndRepliesFollowTheServersCursors() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana], next: "c1"), "c1": SiteCommentsPage(comments: [sam])]
        client.replyPages = [nil: SiteCommentsPage(comments: [leo], next: "r1"), "r1": SiteCommentsPage(comments: [])]
        let model = model(client)
        await model.load()
        #expect(model.hasMore)
        model.loadMore()
        await until { model.threads.count == 2 }
        #expect(client.reads == [nil, "c1"])
        #expect(!model.hasMore)
        model.toggleReplies(of: ana.id)
        await until { model.threads[0].didLoadReplies }
        #expect(model.threads[0].hasMoreReplies)
        model.moreReplies(of: ana.id)
        await until { client.replyReads.count == 2 }
        #expect(client.replyReads == [nil, "r1"])
        model.close()
    }

    @Test func aReplyToAReplyNamesTheTopLevelParentAndTheAccountAnswered() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.replyPages = [nil: SiteCommentsPage(comments: [leo])]
        let model = model(client)
        await model.load()
        model.toggleReplies(of: ana.id)
        await until { model.threads[0].didLoadReplies }
        model.reply(to: model.threads[0].replies[0])
        model.draft = "to leo"
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts[0].parent == ana.id)
        #expect(client.posts[0].replyTo == "l")
        // A reply to the comment itself names nobody.
        model.reply(to: model.threads[0].root)
        model.draft = "to ana"
        model.post()
        await until { client.posts.count == 2 && !model.isPosting }
        #expect(client.posts[1].parent == ana.id)
        #expect(client.posts[1].replyTo == nil)
        model.close()
    }

    /// Block hides the author's comments only once the block went through (review minor).
    @Test func aFailedBlockHidesNothing() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana, sam])]
        let model = model(client)
        var blocked: Set<String> = []
        model.isBlocked = { blocked.contains($0.lowercased()) }
        await model.load()
        var asked = 0
        model.onBlock = { _ in
            asked += 1
            return false
        }
        model.block(model.threads[0].root)
        await until { asked == 1 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(model.threads.map(\.root.handle) == ["ana", "sam"])
        model.onBlock = { comment in
            if let author = comment.authorID { blocked.insert(author.lowercased()) }
            return true
        }
        model.block(model.threads[0].root)
        await until { model.threads.count == 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.root.handle) == ["sam"])
        model.close()
    }

    @Test func tryAgainWithTheSameWordsSendsTheSameId() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.postFailure = .offline
        let model = model(client)
        await model.load()
        model.draft = "hello"
        model.post()
        await until { model.postFailure != nil }
        #expect(model.draft == "hello")
        #expect(model.threads.count == 1)
        client.postFailure = nil
        model.post()
        await until { client.posts.count == 2 && !model.isPosting }
        #expect(client.posts[0].id == client.posts[1].id)
        #expect(model.threads.first?.root.body == "hello")
        model.close()
    }

    @Test func aPausedThreadKeepsTheDraftAndShowsNoFailureLine() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.postFailure = .changed(.readOnly)
        let model = model(client)
        await model.load()
        // The server paused the thread, so its pages say read-only too.
        client.pages = [nil: SiteCommentsPage(comments: [ana], isReadOnly: true)]
        model.draft = "hello"
        model.post()
        await until { model.isReadOnly }
        #expect(model.draft == "hello")
        #expect(model.postFailure == nil)
        #expect(!model.offersWriting)
        model.close()
    }

    /// Owner, 2026-12-12: comment drafts clear on account switch. Another account never sees
    /// the words in the field.
    @Test func aDraftGoesWhenAnotherAccountSignsIn() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client, account: .signedIn(handle: "ana", hasConversations: false))
        await model.load()
        model.draft = "half a thought"
        #expect(model.charactersLeft < FixedChoices.commentBodyLimit)
        model.accountChanged(.signedIn(handle: "bob", hasConversations: false))
        #expect(model.draft == "")
        #expect(model.charactersLeft == FixedChoices.commentBodyLimit)
        model.close()
    }

    /// Signed out between the two accounts: the words still never reach the second one.
    @Test func aDraftGoesWhenAnotherAccountSignsInAfterASignOut() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client, account: .signedIn(handle: "ana", hasConversations: false))
        await model.load()
        model.draft = "half a thought"
        model.accountChanged(.signedOut)
        model.accountChanged(.settingUp)
        model.accountChanged(.signedIn(handle: "bob", hasConversations: false))
        #expect(model.draft == "")
        model.close()
    }

    /// The same person keeps the words: signing in to post them, a session that ended and came
    /// back, setting up, a ban, or another letter case of the handle.
    @Test func aDraftStaysWithTheSamePerson() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client, account: .signedOut)
        await model.load()
        model.draft = "written signed out"
        model.accountChanged(.signedIn(handle: "ana", hasConversations: false))
        #expect(model.draft == "written signed out")
        model.accountChanged(.signedIn(handle: "Ana", hasConversations: true))
        model.accountChanged(.settingUp)
        model.accountChanged(.banned(rule: nil))
        model.accountChanged(.signedOut)
        model.accountChanged(.signedIn(handle: "ana", hasConversations: true))
        #expect(model.draft == "written signed out")
        model.close()
    }

    /// A's post refused after B signed in: A's words never come back into B's field.
    @Test func aRefusedPostNeverGivesItsWordsToTheNextAccount() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.postFailure = .offline
        let started = ReadGate(), hold = ReadGate()
        client.postStarted = started
        client.postHold = hold
        let model = model(client, account: .signedIn(handle: "ana", hasConversations: false))
        await model.load()
        model.draft = "for ana only"
        model.post()
        await started.wait()
        model.accountChanged(.signedIn(handle: "bob", hasConversations: false))
        await hold.open()
        await until { !model.isPosting }
        #expect(model.draft == "")
        model.close()
    }

    @Test func theDraftOwnerChangesOnlyForAnotherHandle() {
        var owner = SiteCommentDraftOwner(.signedOut)
        #expect(owner.follow(.signedIn(handle: "ana", hasConversations: false)) == false)
        #expect(owner.follow(.signedIn(handle: "ANA", hasConversations: true)) == false)
        #expect(owner.follow(.settingUp) == false)
        #expect(owner.follow(.banned(rule: nil)) == false)
        #expect(owner.follow(.signedOut) == false)
        #expect(owner.follow(.signedIn(handle: "bob", hasConversations: false)) == true)
        #expect(owner.handle == "bob")
    }

    /// Drafts kept per host while the sheet is closed: a different account signing in drops
    /// every host's, the same person keeps them.
    @Test func keptDraftsBelongToTheAccountThatWroteThem() {
        var kept = SiteCommentKeptDrafts()
        let ana = SiteCommentsAccount.signedIn(handle: "ana", hasConversations: false)
        let bob = SiteCommentsAccount.signedIn(handle: "bob", hasConversations: false)
        let anas = SiteCommentDraftOwner(ana)
        kept.keep("one", for: "a.com", owner: anas)
        kept.keep("two", for: "b.com", owner: anas)
        #expect(kept.draft(for: "a.com", as: ana).text == "one")
        #expect(kept.draft(for: "b.com", as: .settingUp).text == "two")
        #expect(kept.draft(for: "b.com", as: .settingUp).owner == anas, "the model must know whose words it opens with")
        #expect(kept.draft(for: "a.com", as: bob).text == "")
        #expect(kept.draft(for: "b.com", as: ana).text == "")
        // An empty draft forgets the host's.
        kept.keep("three", for: "a.com", owner: anas)
        kept.keep("", for: "a.com", owner: anas)
        #expect(kept.draft(for: "a.com", as: ana).text == "")
    }

    /// Codex r1: A keeps a draft and signs out; whoever opens the sheet signed out (B may have
    /// signed in and out meanwhile, unseen while the sheet was closed) never sees it.
    @Test func keptDraftsGoWhenTheSheetOpensSignedOut() {
        var kept = SiteCommentKeptDrafts()
        let ana = SiteCommentsAccount.signedIn(handle: "ana", hasConversations: false)
        kept.keep("for ana", for: "a.com", owner: SiteCommentDraftOwner(ana))
        #expect(kept.draft(for: "a.com", as: .signedOut).text == "")
        #expect(kept.draft(for: "a.com", as: ana).text == "")
        // Words written signed out stay for whoever signs in.
        kept.keep("anyone's", for: "a.com", owner: SiteCommentDraftOwner(.signedOut))
        #expect(kept.draft(for: "a.com", as: .signedOut).text == "anyone's")
        #expect(kept.draft(for: "a.com", as: ana).text == "anyone's")
    }

    /// Codex r2: two hosts' drafts written signed out; one sheet open while A signs in, then
    /// closed: the other host's words stay too (they go with whoever signs in).
    @Test func signingInWithOneSheetOpenKeepsTheOtherHostsSignedOutDraft() {
        var kept = SiteCommentKeptDrafts()
        let ana = SiteCommentsAccount.signedIn(handle: "ana", hasConversations: false)
        let nobody = SiteCommentDraftOwner(.signedOut)
        kept.keep("first", for: "a.com", owner: nobody)
        kept.keep("second", for: "b.com", owner: nobody)
        kept.keep("first, signed in", for: "a.com", owner: SiteCommentDraftOwner(ana))
        #expect(kept.draft(for: "b.com", as: ana).text == "second")
    }

    /// Codex r1: opened signed out, A signs in and writes, signs out, and the sheet closes: the
    /// kept draft is still A's, so B never gets it.
    @Test func aDraftKeptAfterASignOutIsStillItsWritersWords() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client, account: .signedOut)
        await model.load()
        model.accountChanged(.signedIn(handle: "ana", hasConversations: false))
        model.draft = "for ana only"
        model.accountChanged(.signedOut)
        #expect(model.draft == "for ana only")
        model.close()
        var kept = SiteCommentKeptDrafts()
        kept.keep(model.draft, for: "nytimes.com", owner: model.draftOwner)
        #expect(kept.draft(for: "nytimes.com", as: .signedIn(handle: "bob", hasConversations: false)).text == "")
    }

    /// A model opened with a kept draft knows whose words they are, whatever the account at open.
    @Test func aModelOpenedWithAKeptDraftKnowsItsWriter() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let owner = SiteCommentDraftOwner(.signedIn(handle: "ana", hasConversations: false))
        let model = SiteCommentsModel(host: "nytimes.com", account: .settingUp, client: client, draft: "for ana only", draftOwner: owner)
        await model.load()
        model.accountChanged(.signedIn(handle: "bob", hasConversations: false))
        #expect(model.draft == "")
        model.close()
    }

    @Test func aSessionThatEndedOffersSignIn() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.postFailure = .changed(.signedOut)
        let model = model(client)
        await model.load()
        model.draft = "hello"
        model.post()
        await until { model.account == .signedOut }
        #expect(model.account == .signedOut)
        #expect(model.draft == "hello")
        model.close()
    }

    @Test func aLikeOnACommentThatIsGoneRemovesIt() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana, sam])]
        client.likeFailure = .changed(.gone)
        let model = model(client)
        await model.load()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        model.toggleLike(sam)
        await until { model.threads.count == 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [ana.id])
        #expect(model.toast == Toast.line(SiteCommentsWording.gone))
        model.close()
    }

    @Test func likeTapsReachTheServerOneAtATimeInOrder() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.likeDelay = 50
        let model = model(client)
        await model.load()
        // Like, unlike, like while the first request is away: the server ends liked.
        model.toggleLike(ana)
        model.toggleLike(ana)
        model.toggleLike(ana)
        await until { client.likes.count == 1 && model.threads[0].root.likeCount == 1 }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(client.likes == [true])
        #expect(model.threads[0].root.isLiked)
        // Like then unlike in a row: the unlike is sent after the like has answered.
        model.toggleLike(model.threads[0].root)
        model.toggleLike(model.threads[0].root)
        model.toggleLike(model.threads[0].root)
        await until { client.likes.count == 2 }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(client.likes == [true, false])
        #expect(!model.threads[0].root.isLiked)
        model.close()
    }

    @Test func signingInMarksOnesOwnComments() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana, sam])]
        let model = model(client, account: .signedOut)
        await model.load()
        #expect(model.canReport(model.threads[0].root))
        model.signedIn(as: .signedIn(handle: "ana", hasConversations: false), resuming: .report(ana.id))
        #expect(model.threads[0].root.isOwn && !model.threads[1].root.isOwn)
        #expect(model.canDelete(model.threads[0].root))
        // One's own comment is not reported after all.
        #expect(model.reporting == nil)
        model.accountChanged(.signedOut)
        #expect(!model.threads[0].root.isOwn)
        model.close()
    }

    @Test func aLaterPageCanPauseOrTurnOffTheThread() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana], next: "c1"), "c1": SiteCommentsPage(comments: [sam], next: "c2", isReadOnly: true)]
        let model = model(client)
        await model.load()
        model.loadMore()
        await until { model.isReadOnly }
        #expect(model.threads.count == 2)
        client.offCursor = "c2"
        model.loadMore()
        await until { model.phase == .off(.host) }
        #expect(model.threads.isEmpty)
        model.close()
    }

    @Test func aFirstPageWithNothingToShowGoesOnToTheNext() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [], next: "c1"), "c1": SiteCommentsPage(comments: [], next: "c2"), "c2": SiteCommentsPage(comments: [sam])]
        let model = model(client)
        await model.load()
        await until { model.threads.count == 1 }
        #expect(client.reads == [nil, "c1", "c2"])
        model.close()
    }

    /// Bug audit W10: the first pages show nothing here and the automatic run of empty pages
    /// ends with a cursor left. The empty list offers the next page, not "No comments yet".
    @Test func anEmptyListWithPagesLeftOffersTheNext() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [], next: "c1")]
        for page in 1...6 { client.pages["c\(page)"] = SiteCommentsPage(comments: [], next: "c\(page + 1)") }
        let model = model(client)
        await model.load()
        await until { client.reads.count == 7 && model.emptyFoot == .more }
        #expect(client.reads == [nil, "c1", "c2", "c3", "c4", "c5", "c6"], "five empty pages after the first, then it waits")
        #expect(model.threads.isEmpty)
        #expect(model.emptyFoot == .more)
        client.pages["c7"] = SiteCommentsPage(comments: [sam])
        model.loadMore()
        await until { model.threads.count == 1 }
        #expect(model.emptyFoot == nil)
        model.close()
    }

    /// Bug audit W10: the automatic next page of an empty list fails. The empty list says so,
    /// with Try Again, and Try Again reads it.
    @Test func anEmptyListWhoseNextPageFailedSaysSo() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [], next: "c1")]
        let model = model(client)
        await model.load()
        await until { model.moreFailed }
        #expect(model.emptyFoot == .failed)
        client.pages["c1"] = SiteCommentsPage(comments: [sam])
        model.loadMore()
        await until { model.threads.count == 1 }
        #expect(model.emptyFoot == nil)
        model.close()
    }

    /// An empty thread with no pages left is the plain empty state.
    @Test func anEmptyThreadWithNoPagesLeftHasNoFoot() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [])]
        let model = model(client)
        await model.load()
        #expect(model.threads.isEmpty)
        #expect(model.emptyFoot == nil)
        model.close()
    }

    @Test func closingWhileAPostIsAwayKeepsItsWordsAsTheDraft() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.postDelay = 500
        let model = model(client)
        await model.load()
        model.draft = "not lost"
        model.post()
        #expect(model.draft.isEmpty)
        model.close()
        #expect(model.draft == "not lost")
    }

    @Test func aThreadThatTurnedOffShowsThatStateAlone() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.likeFailure = .changed(.off)
        let model = model(client)
        await model.load()
        client.readError = .off(.host)
        model.toggleLike(ana)
        await until { model.phase == .off(.host) }
        #expect(model.phase == .off(.host))
        #expect(model.threads.isEmpty)
        model.close()
    }

    @Test func aCardForAnOffThreadShowsTheOffState() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.oneError = .off(.optedOut)
        let model = model(client, openAt: UUID())
        await model.load()
        #expect(model.phase == .off(.optedOut))
        #expect(!model.showsGoneNotice)
        model.close()
    }

    @Test func aCardForACommentThatIsGoneSaysSo() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client, openAt: UUID())
        await model.load()
        #expect(model.phase == .thread)
        #expect(model.showsGoneNotice)
        #expect(model.openedAt == nil, "no row to land on")
        model.close()
    }

    /// Comment mentions §6 rows 30, 31: the sheet opens at the comment it was given. The list
    /// brings it to the top, its row is the one VoiceOver lands on, and its ground is tinted.
    @Test func row30_row31_theCommentTheSheetOpensAtIsBroughtToTheTopAndMarked() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana, sam])]
        let model = model(client, openAt: sam.id)
        await model.load()
        #expect(model.openedAt == sam.id)
        #expect(model.highlighted == sam.id)
        #expect(model.scrollTarget?.id == sam.id)
        #expect(model.scrollTarget?.atTop == true)
        #expect(model.scrollTarget?.reply == nil)
        model.close()
    }

    /// Row 37: a reply the sheet opens at shows under its parent. The parent goes to the top, the
    /// list then shows all of the reply, and the reply is the comment marked.
    @Test func row37_aReplyTheSheetOpensAtIsMarkedUnderItsParent() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.oneFound = (leo, ana)
        let model = model(client, openAt: leo.id)
        await model.load()
        #expect(model.threads.first?.id == ana.id)
        #expect(model.scrollTarget?.id == ana.id)
        #expect(model.scrollTarget?.reply == leo.id)
        #expect(model.openedAt == leo.id)
        #expect(model.highlighted == leo.id)
        model.close()
    }

    /// Row 52b3 with row 37: a reply the sheet opens at, under a parent Messages is still
    /// deleting that the first page did not hold. The parent shows as "Deleted comment", never its
    /// words, and a refusal later puts it back.
    @Test func row52b3_row37_aParentStillBeingDeletedStaysDeletedAboveTheOpenedReply() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.oneFound = (leo, ana)
        let model = model(client, openAt: leo.id)
        model.isDeleting = { $0 == ana.id }
        await model.load()
        #expect(model.threads.first?.id == ana.id, "the reply still shows under its parent's place")
        #expect(model.threads.first?.root.state == .deleted)
        #expect(model.threads.first?.root.body == "")
        #expect(model.threads.first?.root.handle == nil)
        #expect(model.threads.first?.replies.map(\.id) == [leo.id])
        #expect(model.openedAt == leo.id)
        #expect(model.deleteRefused(ana.id), "the sheet kept the parent for a refusal")
        await until { model.threads.first { $0.id == ana.id }?.root.body == ana.body }
        #expect(model.threads.first { $0.id == ana.id }?.root.body == ana.body)
        model.close()
    }

    /// The comments Messages is still deleting, changed by a test.
    final class Deleting {
        var ids: Set<UUID>
        init(_ ids: Set<UUID>) { self.ids = ids }
    }

    /// Row 52b3 with row 37: the reply a card opens at, and its parent, are both being deleted.
    /// The sheet says it is gone. The parent's Delete goes through; the reply's is refused: the
    /// reply comes back read again, under its parent as it is now ("Deleted comment"), never the
    /// parent's old words, and the line goes.
    @Test func row52b3_row37_aCardsCommentStillBeingDeletedComesBackOnARefusal() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.oneFound = (leo, ana)
        let deleting = Deleting([leo.id, ana.id])
        let model = model(client, openAt: leo.id)
        model.isDeleting = { deleting.ids.contains($0) }
        await model.load()
        #expect(model.showsGoneNotice)
        #expect(model.threads.map(\.id) == [sam.id])
        var gone = ana
        gone.state = .deleted
        gone.handle = nil
        gone.body = ""
        client.oneFound = (leo, gone)
        deleting.ids = []
        #expect(model.deleteRefused(leo.id), "the sheet kept the card's comment for a refusal")
        await until { !model.showsGoneNotice }
        #expect(!model.showsGoneNotice)
        #expect(model.threads.first?.id == ana.id)
        #expect(model.threads.first?.root.state == .deleted, "the parent as it is now")
        #expect(model.threads.first?.root.body == "")
        #expect(model.threads.first?.replies.map(\.id) == [leo.id])
        #expect(model.toast != nil, "Couldn't delete.")
        #expect(!model.deleteRefused(leo.id), "once")
        model.close()
    }

    /// Row 52b3: a refused card comment joins its thread as the sheet shows it now. A reply
    /// posted while it was hidden stays, and its post still lands.
    @Test func row52b3_aRefusedCardCommentJoinsTheRepliesShownMeanwhile() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.replyPages = [nil: SiteCommentsPage(comments: [])]
        client.oneFound = (leo, ana)
        client.postDelay = 500
        let deleting = Deleting([leo.id])
        let model = model(client, openAt: leo.id)
        model.isDeleting = { deleting.ids.contains($0) }
        await model.load()
        #expect(model.showsGoneNotice)
        model.reply(to: ana)
        model.draft = "meanwhile"
        model.post()
        await until { client.posts.count == 1 }
        deleting.ids = []
        #expect(model.deleteRefused(leo.id))
        await until { !model.showsGoneNotice }
        let replies = model.threads.first { $0.id == ana.id }?.replies ?? []
        #expect(replies.first?.id == leo.id, "the refused reply, oldest first")
        #expect(replies.contains { $0.isPending }, "the reply being posted stays")
        await until { !model.isPosting }
        #expect(model.threads.first { $0.id == ana.id }?.replies.contains { $0.body == "meanwhile" && !$0.isPending } == true, "and lands")
        model.close()
    }

    /// Row 52b3: the refused card comment's read fails at first. The sheet asks again until a
    /// read answers, then puts it under its parent, whose other replies are one tap above it.
    @Test func row52b3_aRefusedCardCommentIsReadAgainUntilAReadAnswers() async {
        let client = Client()
        let parent = SiteComment(authorID: "a", handle: "ana", body: "first", created: Date(), replyCount: 3)
        client.pages = [nil: SiteCommentsPage(comments: [parent])]
        client.oneFound = (leo, parent)
        let deleting = Deleting([leo.id])
        let model = model(client, openAt: leo.id)
        model.restoreRetry = .milliseconds(20)
        model.isDeleting = { deleting.ids.contains($0) }
        await model.load()
        #expect(model.showsGoneNotice)
        client.oneError = .failed(.offline)
        deleting.ids = []
        #expect(model.deleteRefused(leo.id))
        // The read at open, the one the refusal asked, and one asked again.
        await until { client.oneReads >= 3 }
        #expect(model.showsGoneNotice, "no answer yet")
        client.oneError = nil
        await until { !model.showsGoneNotice }
        #expect(!model.showsGoneNotice, "asked again, and back")
        let thread = model.threads.first { $0.id == parent.id }
        #expect(thread?.replies.map(\.id) == [leo.id])
        #expect(thread?.isExpanded == true)
        #expect(thread?.earlierReplies == 2, "the other two replies one tap above it")
        model.close()
    }

    /// Row 52b3: the refused card comment's read answers that the thread is off. The sheet shows
    /// the off state alone.
    @Test func row52b3_aRefusedCardCommentsReadThatIsOffShowsTheOffState() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.oneFound = (leo, ana)
        let deleting = Deleting([leo.id])
        let model = model(client, openAt: leo.id)
        model.isDeleting = { deleting.ids.contains($0) }
        await model.load()
        #expect(model.showsGoneNotice)
        client.oneError = .off(.optedOut)
        deleting.ids = []
        #expect(model.deleteRefused(leo.id))
        await until { model.phase == .off(.optedOut) }
        #expect(model.phase == .off(.optedOut))
        #expect(!model.showsGoneNotice)
        model.close()
    }

    /// Row 52b3: a reply a read left out while Messages deleted it comes back on a refusal without
    /// adding to its thread's count (the server's count had it all along).
    @Test func row52b3_aReplyAReadLeftOutComesBackWithoutAddingToTheCount() async {
        let client = Client()
        let parent = SiteComment(authorID: "a", handle: "ana", body: "first", created: Date(), replyCount: 2)
        client.pages = [nil: SiteCommentsPage(comments: [parent])]
        client.replyPages = [nil: SiteCommentsPage(comments: [leo, sam])]
        client.oneFound = (leo, parent)
        let deleting = Deleting([leo.id])
        let model = model(client)
        model.isDeleting = { deleting.ids.contains($0) }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads.first?.didLoadReplies == true }
        #expect(model.threads.first?.replies.map(\.id) == [sam.id])
        deleting.ids = []
        #expect(model.deleteRefused(leo.id))
        await until { model.threads.first?.replies.map(\.id) == [leo.id, sam.id] }
        #expect(model.threads.first?.replies.map(\.id) == [leo.id, sam.id])
        #expect(model.threads.first?.root.replyCount == 2, "still the server's count")
        model.close()
    }

    @Test func theComposerFollowsTheAccount() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client)
        await model.load()
        model.reply(to: ana)
        #expect(model.replyTarget != nil)
        model.accountChanged(.banned(rule: nil))
        #expect(model.replyTarget == nil)
        #expect(!model.canReply(ana) && !model.canReport(ana))
        #expect(SiteCommentsWording.banned(rule: 6) == "Your account was closed for breaking a rule: Spam and scams.")
        model.accountChanged(.signedOut)
        #expect(model.offersWriting && model.canReport(ana))
        model.close()
    }

    /// A next page that fails says so at the foot, with Try Again that asks again (review §4).
    @Test func aFailedNextPageSaysSoAndTriesAgain() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana], next: "c1")]
        let model = model(client)
        await model.load()
        model.loadMore()
        await until { model.moreFailed }
        #expect(model.moreFailed)
        #expect(model.hasMore, "the page can be asked for again")
        client.pages["c1"] = SiteCommentsPage(comments: [sam])
        model.loadMore()
        #expect(!model.moreFailed, "Try Again clears the line while it asks")
        await until { model.threads.count == 2 }
        #expect(model.threads.count == 2)
        #expect(!model.moreFailed)
        model.close()
    }

    /// Signed in on a phone still setting up: no sign-in offer, no writing, one line (review §4).
    @Test func aPhoneSettingUpIsNotOfferedSignIn() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        let model = model(client, account: .settingUp)
        await model.load()
        #expect(!model.offersWriting)
        #expect(!model.canReply(ana) && !model.canReport(ana))
        #expect(SiteCommentsWording.counter(-3) == "3 characters over the limit")
        // One plural key: without the catalog (package tests) 1 reads "1 characters left".
        #expect(SiteCommentsWording.counter(2) == "2 characters left")
        model.close()
    }

    @Test func eachStateHasItsSentence() {
        #expect(SiteCommentsWording.message(SiteCommentsOff.optedOut) == "This site's owner turned off Site Comments.")
        #expect(SiteCommentsWording.message(SiteCommentsOff.host) == "Comments are off for this site.")
        #expect(SiteCommentsWording.message(SiteCommentsOff.everywhere) == "Site Comments are off right now.")
        #expect(SiteCommentsWording.message(SiteCommentsPostFailure.limited(seconds: 240)) == "You can post again in 4 min.")
        #expect(SiteCommentsWording.message(SiteCommentsPostFailure.limited(seconds: 40)) == "You can post again in 40 s.")
    }

    @Test func aLimitCountsDownToItsEnd() async {
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        client.postFailure = .limited(seconds: 240)
        let model = model(client)
        await model.load()
        model.draft = "hello"
        let before = Date()
        model.post()
        await until { model.postFailure != nil }
        let end = model.limitEnds
        #expect(model.isLimited && !model.canPost)
        #expect(end.map { abs($0.timeIntervalSince(before) - 240) < 5 } == true)
        // Answering a comment keeps the limit: Post stays held.
        model.reply(to: model.threads[0].root)
        #expect(model.isLimited && !model.canPost)
        model.close()

        let start = Date(timeIntervalSince1970: 1_000_000)
        let limit = start.addingTimeInterval(240)
        #expect(SiteCommentsWording.limitLine(until: limit, now: start) == "You can post again in 4 min.")
        #expect(SiteCommentsWording.limitLine(until: limit, now: start.addingTimeInterval(61)) == "You can post again in 3 min.")
        #expect(SiteCommentsWording.limitLine(until: limit, now: start.addingTimeInterval(200)) == "You can post again in 40 s.")
        // Past the end, before Post is back: never "0 s".
        #expect(SiteCommentsWording.limitLine(until: limit, now: start.addingTimeInterval(241)) == "You can post again in 1 s.")
    }

    @Test func twoLinksToOneSiteAreSpokenApart() {
        func names(_ body: String) -> [String] { SiteCommentText.spokenNames(CommentLinks.links(in: body)) }
        #expect(names("see https://nytimes.com/a/gift-cookies.html and https://example.com") == ["nytimes.com", "example.com"])
        #expect(names("https://www.nytimes.com/2026/12/04/gift-cookies.html or https://nytimes.com/2026/pie_crust")
            == ["nytimes.com, gift cookies", "nytimes.com, pie crust"])
        // No words to tell them apart (ids, the same slug, no path): their place among them.
        #expect(names("https://nytimes.com/123 https://nytimes.com/456") == ["nytimes.com 1", "nytimes.com 2"])
        #expect(names("https://nytimes.com https://nytimes.com/cooking https://nytimes.com/x/cooking")
            == ["nytimes.com 1", "nytimes.com 2", "nytimes.com 3"])
        #expect(SiteCommentText.spoken("a https://nytimes.com/1 b https://nytimes.com/2")
            == "a Link, nytimes.com 1 b Link, nytimes.com 2")
    }

    @Test func aFreshCommentIsSpokenAsNow() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // The server's clock a little ahead of the phone's.
        #expect(SiteCommentsWording.spokenAge(of: now.addingTimeInterval(2), now: now) == "now")
        #expect(SiteCommentsWording.spokenAge(of: now.addingTimeInterval(-30), now: now) == "now")
        #expect(SiteCommentsWording.spokenAge(of: now.addingTimeInterval(-7200), now: now) == "2 hours ago")
    }

    /// Independent round 43, item 2: a delete started in one open sheet hides the already-loaded
    /// row (root, root with replies, or reply) in another open sheet on the same thread, and a
    /// later refusal puts it back with its reply count intact.
    @Test func row_i43_2_aDeleteInAnotherSheetHidesTheLoadedRow() async {
        let client = Client()
        let rootWithReply = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "parent", created: Date(), replyCount: 1)
        let ownReply = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "reply", created: Date())
        let lone = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "solo", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [rootWithReply, lone])]
        client.replyPages = [nil: SiteCommentsPage(comments: [ownReply])]
        client.stored = [rootWithReply.id: (rootWithReply, nil), ownReply.id: (ownReply, rootWithReply), lone.id: (lone, nil)]

        let first = model(client)
        let second = model(client)
        defer { first.close(); second.close() }
        await first.load()
        await second.load()
        second.toggleReplies(of: rootWithReply.id)
        await until { second.threads[0].didLoadReplies }
        #expect(second.threads.map(\.id) == [rootWithReply.id, lone.id])

        // Deleting the lone root in another sheet removes it from the loaded second sheet.
        second.deletingChanged([lone.id])
        #expect(second.threads.map(\.id) == [rootWithReply.id])
        #expect(second.deleteRefused(lone.id))
        await until { second.threads.map(\.id) == [rootWithReply.id, lone.id] }
        #expect(second.threads.map(\.id) == [rootWithReply.id, lone.id])
        #expect(second.toast == "Couldn't delete")

        // Deleting a reply removes it and decrements the parent's replyCount; refusal restores both.
        second.deletingChanged([ownReply.id])
        #expect(second.threads[0].replies.isEmpty)
        #expect(second.threads[0].root.replyCount == 0)
        #expect(second.deleteRefused(ownReply.id))
        await until { second.threads[0].replies.map(\.id) == [ownReply.id] }
        #expect(second.threads[0].replies.map(\.id) == [ownReply.id])
        #expect(second.threads[0].root.replyCount == 1)

        // Deleting a root with replies keeps its place as `.deleted`; refusal restores its body.
        second.deletingChanged([rootWithReply.id])
        #expect(second.threads[0].root.state == .deleted)
        #expect(second.threads[0].root.body.isEmpty)
        #expect(second.deleteRefused(rootWithReply.id))
        await until { second.threads[0].root.state == .visible }
        #expect(second.threads[0].root.state == .visible)
        #expect(second.threads[0].root.body == "parent")
    }

    /// Codex round 47, item 2: a read started in a second sheet before a comment is deleted must
    /// not bring the deleted comment back once the delete finishes and Messages clears
    /// `commentsDeleting`, while a read started after the deletion shows a reused id.
    @Test func row_c47_2_aReadBegunBeforeADeleteNeverBringsItBack() async {
        let client = Client()
        let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "mine", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [own, ana])]

        let first = model(client)
        let second = model(client)
        defer { first.close(); second.close() }
        await first.load()
        await second.load()
        #expect(first.threads.map(\.id) == [own.id, ana.id])
        #expect(second.threads.map(\.id) == [own.id, ana.id])

        // Hold a refresh begun in the second sheet before the first sheet deletes the comment.
        let started = ReadGate(), hold = ReadGate()
        client.readStarted = started
        client.readHold = hold
        let refresh = Task { await second.load() }
        await started.wait()

        // First sheet deletes; Messages marks it pending then confirms the deletion.
        first.delete(own)
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        second.deletingChanged([own.id])
        second.deletingChanged([])
        client.readStarted = nil
        client.readHold = nil
        second.deleteConfirmed(own.id)

        // Release the earlier stale read: the deleted comment does not come back.
        await hold.open()
        await refresh.value
        await until { second.isIdleForTesting }
        #expect(second.threads.map(\.id) == [ana.id], "stale read does not bring the deleted comment back")

        // A read started after the deletion shows a comment with the same id.
        let reused = SiteComment(id: own.id, authorID: "me", handle: "me", isOwn: true, body: "reused", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [reused, ana])]
        await second.load()
        #expect(second.threads.map(\.id) == [own.id, ana.id], "later read shows a reused id")
        #expect(second.threads.first?.root.body == "reused")
    }

    /// Independent round 44, item 2: opening at a deleted placeholder on the first page shows the
    /// gone notice without highlighting or setting `openedAt`, and keeps its replies intact.
    @Test func row_i44_2_aDeletedTargetOnTheFirstPageShowsGone() async {
        let client = Client()
        let deleted = SiteComment(handle: nil, body: "", created: Date(), replyCount: 1, state: .deleted)
        let reply = SiteComment(authorID: "l", handle: "leo", body: "still here", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [deleted, ana])]
        client.replyPages = [nil: SiteCommentsPage(comments: [reply])]

        let model = model(client, openAt: deleted.id)
        defer { model.close() }
        await model.load()

        #expect(model.showsGoneNotice, "a deleted first-page target shows the gone notice")
        #expect(model.openedAt == nil, "not marked as openedAt")
        #expect(model.highlighted == nil, "not highlighted")
        #expect(model.scrollTarget == nil, "does not scroll to the deleted placeholder")
        #expect(client.oneReads == 0)
        #expect(model.threads.map(\.id) == [deleted.id, ana.id])
        #expect(model.threads[0].root.state == .deleted && model.threads[0].root.replyCount == 1)

        model.toggleReplies(of: deleted.id)
        await until { model.threads[0].didLoadReplies }
        #expect(model.threads[0].replies.map(\.id) == [reply.id], "its replies remain intact")
    }

    /// Codex round 48, item 2 / Codex round 49, item 2: reopening a thread while a Delete is
    /// pending and holding its first read must not show the deleted comment once Messages confirms
    /// the deletion before the read returns.
    @Test func row_c48_2_aSheetOpenedDuringADeleteNeverBringsItBack() async {
        let client = Client()
        let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "mine", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [own, ana])]

        var deleting: Set<UUID> = [own.id]
        let model = model(client)
        model.isDeleting = { deleting.contains($0) }
        defer { model.close() }

        model.deletingChanged(deleting)

        // Hold the first read (begun before the server finishes deleting).
        let started = ReadGate(), hold = ReadGate()
        client.readStarted = started
        client.readHold = hold
        let firstLoad = Task { await model.load() }
        await started.wait()

        // The server confirms the Delete and the pending set empties.
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        deleting = []
        model.deletingChanged([])
        client.readStarted = nil
        client.readHold = nil
        model.deleteConfirmed(own.id)

        // The stale first read returns containing the deleted comment: it does not show.
        await hold.open()
        await firstLoad.value
        await until { model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [ana.id], "confirmed deletion keeps the stale first read from showing the deleted comment")
    }

    /// Codex round 48, item 4: opening at a first-page comment with replies whose Delete is still
    /// pending shows the deleted placeholder and the gone notice; when Messages refuses the Delete,
    /// the gone notice clears and the comment comes back.
    @Test func row_c48_4_aRefusedDeleteClearsTheGoneNotice() async {
        let client = Client()
        let pending = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "parent", created: Date(), replyCount: 1)
        client.pages = [nil: SiteCommentsPage(comments: [pending, ana])]
        client.stored = [pending.id: (pending, nil)]

        var deleting: Set<UUID> = [pending.id]
        let model = model(client, openAt: pending.id)
        model.isDeleting = { deleting.contains($0) }
        defer { model.close() }
        await model.load()

        #expect(model.showsGoneNotice, "pending delete on the first page shows the gone notice")
        #expect(model.threads.map(\.id) == [pending.id, ana.id])
        #expect(model.threads[0].root.state == .deleted)

        deleting = []
        #expect(model.deleteRefused(pending.id))
        await until { !model.showsGoneNotice && model.threads.first?.root.state == .visible }
        #expect(!model.showsGoneNotice, "a refused Delete clears the gone notice")
        #expect(model.threads[0].root.state == .visible, "the comment comes back")
        #expect(model.threads[0].root.body == "parent")
        #expect(model.threads[0].root.replyCount == 1)
        #expect(model.toast == "Couldn't delete")
        #expect(!model.deleteRefused(pending.id), "reported once")
    }

    /// Codex round 49, item 1: opening a sheet during a pending Delete with the first read held
    /// must keep the comment when the refusal arrives, whether the refusal arrives before or after
    /// `commentsDeleting` empties.
    @Test func row_c49_1_aRefusalBeforeTheSetEmptiesKeepsTheComment() async {
        // Order 1: refusal arrives before the pending set empties.
        do {
            let client = Client()
            let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "mine", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
            client.stored = [own.id: (own, nil)]

            var deleting: Set<UUID> = [own.id]
            let model = model(client)
            model.isDeleting = { deleting.contains($0) }
            defer { model.close() }
            model.deletingChanged(deleting)

            let started = ReadGate(), hold = ReadGate()
            client.readStarted = started
            client.readHold = hold
            let firstLoad = Task { await model.load() }
            await started.wait()

            #expect(!model.deleteRefused(own.id), "nothing loaded yet to restore")
            deleting = []
            model.deletingChanged([])

            client.readStarted = nil
            client.readHold = nil
            await hold.open()
            await firstLoad.value
            await until { model.threads.map(\.id) == [own.id, ana.id] }
            #expect(model.threads.map(\.id) == [own.id, ana.id], "refusal before empty set keeps the comment")
            #expect(model.toast == nil)
        }

        // Order 2: the pending set empties before the refusal arrives.
        do {
            let client = Client()
            let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "mine", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
            client.stored = [own.id: (own, nil)]

            var deleting: Set<UUID> = [own.id]
            let model = model(client)
            model.isDeleting = { deleting.contains($0) }
            defer { model.close() }
            model.deletingChanged(deleting)

            let started = ReadGate(), hold = ReadGate()
            client.readStarted = started
            client.readHold = hold
            let firstLoad = Task { await model.load() }
            await started.wait()

            deleting = []
            model.deletingChanged([])
            #expect(!model.deleteRefused(own.id), "nothing loaded yet to restore")

            client.readStarted = nil
            client.readHold = nil
            await hold.open()
            await firstLoad.value
            await until { model.threads.map(\.id) == [own.id, ana.id] }
            #expect(model.threads.map(\.id) == [own.id, ana.id], "empty set before refusal keeps the comment")
            #expect(model.toast == nil)
        }

        // Order 1 with read returning before `isDeleting` clears: refusal reread keeps it visible.
        do {
            let client = Client()
            let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "mine", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
            client.stored = [own.id: (own, nil)]

            let deleting: Set<UUID> = [own.id]
            let model = model(client)
            model.isDeleting = { deleting.contains($0) }
            defer { model.close() }
            model.deletingChanged(deleting)

            let started = ReadGate(), hold = ReadGate()
            client.readStarted = started
            client.readHold = hold
            let firstLoad = Task { await model.load() }
            await started.wait()

            #expect(!model.deleteRefused(own.id))

            client.readStarted = nil
            client.readHold = nil
            await hold.open()
            await firstLoad.value
            await until { model.threads.map(\.id) == [own.id, ana.id] }
            #expect(model.threads.map(\.id) == [own.id, ana.id], "refusal reread keeps the comment even before the pending set clears")
        }
    }

    /// Codex round 49, item 2: a second sheet that never saw an id in `commentsDeleting` drops its
    /// loaded row on `deleteConfirmed`, suppresses it from an earlier held read, and shows a
    /// comment reusing that id on a later read; a top-level comment with replies stays as a
    /// deleted placeholder.
    @Test func row_c49_2_aConfirmedDeleteReachesASheetThatMissedThePendingSet() async {
        let client = Client()
        let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "solo", created: Date())
        let parentWithReply = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "parent", created: Date(), replyCount: 1)
        client.pages = [nil: SiteCommentsPage(comments: [own, parentWithReply, ana])]
        var deletedParent = parentWithReply
        deletedParent.state = .deleted
        deletedParent.authorID = nil
        deletedParent.handle = nil
        deletedParent.body = ""
        deletedParent.isOwn = false
        client.stored = [parentWithReply.id: (deletedParent, nil)]

        let second = model(client)
        defer { second.close() }
        await second.load()
        #expect(second.threads.map(\.id) == [own.id, parentWithReply.id, ana.id])

        // Hold a refresh begun before the confirmation arrives.
        let started = ReadGate(), hold = ReadGate()
        client.readStarted = started
        client.readHold = hold
        let refresh = Task { await second.load() }
        await started.wait()

        // The second sheet never sees either id pending (only the empty set, or nothing), then
        // receives confirmed-delete events directly.
        client.pages = [nil: SiteCommentsPage(comments: [deletedParent, ana])]
        client.readStarted = nil
        client.readHold = nil
        second.deletingChanged([])
        second.deleteConfirmed(own.id)
        second.deleteConfirmed(parentWithReply.id)
        #expect(second.threads.map(\.id) == [parentWithReply.id, ana.id], "lone row leaves immediately")
        #expect(second.threads[0].root.state == .deleted && second.threads[0].root.body.isEmpty, "parent with replies becomes deleted placeholder")

        // The earlier stale read returns: neither confirmed comment comes back.
        await hold.open()
        await refresh.value
        await until { second.isIdleForTesting }
        #expect(second.threads.map(\.id) == [parentWithReply.id, ana.id], "earlier read does not bring the confirmed delete back")
        #expect(second.threads[0].root.state == .deleted)

        // A later read shows a comment reusing the deleted id.
        let reused = SiteComment(id: own.id, authorID: "me", handle: "me", isOwn: true, body: "reused", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [reused, ana])]
        await second.load()
        #expect(second.threads.map(\.id) == [own.id, ana.id], "later read shows a comment reusing the id")
        #expect(second.threads.first?.root.body == "reused")
    }

    /// Codex round 51, item 1: deleting a root comment with surviving replies keeps the "Deleted
    /// comment" placeholder even though production `/one` returns nil for non-visible roots, and
    /// removes the placeholder once its replies are gone.
    @Test func row_c51_1_deletingARootWithSurvivingRepliesKeepsThePlaceholder() async throws {
        let client = Client()
        let parent = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "parent", created: Date(), replyCount: 1)
        var deletedParent = parent
        deletedParent.state = .deleted
        deletedParent.authorID = nil
        deletedParent.handle = nil
        deletedParent.body = ""
        deletedParent.isOwn = false
        client.pages = [nil: SiteCommentsPage(comments: [parent, sam])]
        client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [leo])]]
        client.stored = [parent.id: (deletedParent, nil), leo.id: (leo, deletedParent)]
        client.deleteWithinWindowOutcome = .deleted

        let model = model(client)
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies }
        #expect(model.threads[0].replies.map(\.id) == [leo.id])
        // Production `/one` answers nil for a deleted root.
        let deletedOne = try await client.one(parent.id, host: "nytimes.com")
        #expect(deletedOne == nil)

        model.delete(parent)
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [parent.id, sam.id], "surviving replies keep the deleted placeholder")
        #expect(model.threads[0].root.state == .deleted)
        #expect(model.threads[0].root.body.isEmpty)
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        // Once its last reply is deleted too, the confirmation read removes the thread.
        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.stored[leo.id] = nil
        client.repliesGone = [parent.id]
        model.deleteConfirmed(leo.id)
        await until { model.threads.map(\.id) == [sam.id] && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [sam.id])
    }

    /// Codex round 51, item 2: unblocking an author whose rows left memory on block refreshes
    /// every loaded top-level page and expanded reply list without a manual reload.
    @Test func row_c51_2_unblockRefreshesLoadedPagesAndExpandedReplies() async {
        let client = Client()
        let robinRoot1 = SiteComment(authorID: "r", handle: "robin", body: "robin p1", created: Date())
        let robinRoot2 = SiteComment(authorID: "r", handle: "robin", body: "robin p2", created: Date())
        let robinReply = SiteComment(authorID: "r", handle: "robin", body: "robin reply", created: Date())
        let rootWithReplies = SiteComment(authorID: "a", handle: "ana", body: "first", created: Date(), replyCount: 2)
        client.pages = [
            nil: SiteCommentsPage(comments: [rootWithReplies, robinRoot1], next: "c1"),
            "c1": SiteCommentsPage(comments: [sam, robinRoot2]),
        ]
        client.repliesByParent = [rootWithReplies.id: [nil: SiteCommentsPage(comments: [leo, robinReply])]]
        client.stored = [
            rootWithReplies.id: (rootWithReplies, nil), robinRoot1.id: (robinRoot1, nil),
            sam.id: (sam, nil), robinRoot2.id: (robinRoot2, nil),
            leo.id: (leo, rootWithReplies), robinReply.id: (robinReply, rootWithReplies),
        ]

        var blocked: Set<String> = []
        let model = model(client)
        model.isBlocked = { blocked.contains($0.lowercased()) }
        model.onBlock = { _ in
            blocked.insert("r")
            return true
        }
        defer { model.close() }

        await model.load()
        model.loadMore()
        await until { model.threads.count == 4 }
        model.toggleReplies(of: rootWithReplies.id)
        await until { model.threads[0].didLoadReplies }
        #expect(model.threads.map(\.id) == [rootWithReplies.id, robinRoot1.id, sam.id, robinRoot2.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id, robinReply.id])

        // Block Robin and wait for the sheet to settle: all of Robin's rows leave both loaded
        // pages and the expanded sub-thread.
        model.block(robinRoot1)
        await until {
            model.windowReadsForTesting >= 1 && model.isIdleForTesting
                && model.threads.map(\.id) == [rootWithReplies.id, sam.id]
                && model.threads[0].replies.map(\.id) == [leo.id]
        }
        #expect(model.threads.map(\.id) == [rootWithReplies.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        // Unblock Robin through Messages: loaded top-level pages and expanded replies converge.
        blocked.remove("r")
        model.friendsChanged(blocksChanged: ["r"])
        await until {
            model.windowReadsForTesting >= 2 && model.isIdleForTesting
                && model.threads.map(\.id) == [rootWithReplies.id, robinRoot1.id, sam.id, robinRoot2.id]
                && model.threads[0].replies.map(\.id) == [leo.id, robinReply.id]
        }
        #expect(model.threads.map(\.id) == [rootWithReplies.id, robinRoot1.id, sam.id, robinRoot2.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id, robinReply.id])
    }

    /// Codex round 51, item 3 / round 52, item 7: a Post whose response is lost after storage
    /// reconciles with its recovery window re-read and never inserts a duplicate row on an
    /// unchanged retry.
    @Test func row_c51_3_lostPostResponseRecoveredByRereadNeverDuplicatesOnRetry() async {
        // Case A: recovery window re-read completes before Try Again — clears failed state and retry draft.
        do {
            let client = Client()
            client.pages = [nil: SiteCommentsPage(comments: [ana])]
            client.storeBeforePostFailure = true
            client.postFailure = .offline
            let model = model(client)
            defer { model.close() }
            await model.load()

            model.draft = "stored then lost"
            model.post()
            // Wait for the recovery window read, nonpending stored row, and idle model (c52 item 7).
            await until {
                client.reads.count >= 2 && model.windowReadsForTesting >= 1
                    && !model.isPosting && model.threads.first?.root.isPending == false && model.isIdleForTesting
            }
            #expect(model.threads.count == 2)
            #expect(model.threads[0].root.body == "stored then lost")
            #expect(!model.threads[0].root.isPending)
            #expect(model.postFailure == nil, "recovery read cleared failed state")
            #expect(model.draft.isEmpty, "recovery read cleared the matching retry draft")
            model.post()
            await until { !model.isPosting && model.isIdleForTesting }
            #expect(client.posts.count == 1, "no duplicate post after recovery")
            #expect(Set(model.threads.map(\.id)).count == model.threads.count)
        }

        // Case B: unchanged retry tapped while recovery window re-read is still held — id stays unique.
        do {
            let client = Client()
            let postID = UUID()
            client.enqueueID(postID)
            client.pages = [nil: SiteCommentsPage(comments: [ana])]
            client.storeBeforePostFailure = true
            client.postFailure = .offline

            let model = model(client)
            defer { model.close() }
            await model.load()

            let readStarted = ReadGate(), readHold = ReadGate()
            client.holdNextRead(cursor: nil, started: readStarted, hold: readHold, snapshotBeforeHold: false)

            model.draft = "unchanged retry"
            model.post()
            await readStarted.wait()
            await until { model.postFailure == .offline }
            #expect(model.draft == "unchanged retry")
            #expect(model.threads.map(\.id) == [ana.id])

            // Tap Try Again unchanged while recovery window re-read is held, and hold the retry response.
            client.postFailure = nil
            let retryStarted = ReadGate(), retryHold = ReadGate()
            client.postStarted = retryStarted
            client.postHold = retryHold
            model.post()
            await retryStarted.wait()
            #expect(model.threads.map(\.id) == [postID, ana.id], "single pending row")

            // Recovery window re-read finishes before the retry response arrives, then retry returns.
            await readHold.open()
            await until { model.threads.first?.root.isPending == false }
            client.postStarted = nil
            client.postHold = nil
            await retryHold.open()
            await until { !model.isPosting && model.isIdleForTesting }
            #expect(client.posts.map(\.id) == [postID, postID])
            #expect(model.threads.map(\.id) == [postID, ana.id], "no duplicate row after recovery and retry")
            #expect(Set(model.threads.map(\.id)).count == model.threads.count)

            // A subsequent page load must not trap on duplicate keys.
            client.pages = [nil: SiteCommentsPage(comments: [model.threads[0].root, ana])]
            await model.load()
            #expect(model.threads.map(\.id) == [postID, ana.id])
        }
    }

    /// Codex round 51, item 4: a refused Delete delivered via both direct `.notDeleted` and
    /// `commentDeleteRefused` restores the comment in both delivery orders when the first window
    /// re-read is held.
    @Test func row_c51_4_refusedDeleteRestoresInBothDeliveryOrdersWithHeldReread() async {
        // Order 1: direct `.notDeleted` arrives first, first window re-read is held, then
        // `deleteRefused` arrives and marks the window dirty for one coalesced follow-up read.
        do {
            let client = Client()
            let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "keep me", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
            client.stored = [own.id: (own, nil)]
            client.deleteWithinWindowOutcome = .notDeleted(.server)

            let model = model(client)
            defer { model.close() }
            await model.load()

            let read1Started = ReadGate(), read1Hold = ReadGate()
            client.holdNextRead(cursor: nil, started: read1Started, hold: read1Hold, snapshotBeforeHold: true)

            model.delete(own)
            await read1Started.wait()
            #expect(model.threads.map(\.id) == [ana.id], "still hidden while first window re-read is held")
            #expect(model.toast != nil)

            // Refusal observer runs before the first window re-read finishes.
            #expect(!model.deleteRefused(own.id), "direct answer already handled this attempt")
            await read1Hold.open()
            await until { model.threads.map(\.id) == [own.id, ana.id] && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [own.id, ana.id], "coalesced window re-read restores the comment")
            #expect(model.threads[0].root.body == "keep me")
        }

        // Order 2: `deleteRefused` arrives first, first window re-read is held, then direct
        // `.notDeleted` arrives second.
        do {
            let client = Client()
            let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "keep me too", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
            client.stored = [own.id: (own, nil)]
            client.deleteWithinWindowOutcome = .notDeleted(.server)
            let delStarted = ReadGate(), delHold = ReadGate()
            client.deleteWindowStarted = delStarted
            client.deleteWindowHold = delHold

            let model = model(client)
            defer { model.close() }
            await model.load()

            let read1Started = ReadGate(), read1Hold = ReadGate()
            client.holdNextRead(cursor: nil, started: read1Started, hold: read1Hold, snapshotBeforeHold: true)

            model.delete(own)
            await delStarted.wait()

            // Refusal observer arrives first and starts the held window re-read.
            #expect(model.deleteRefused(own.id), "observer handles this attempt once")
            await read1Started.wait()

            // Direct `.notDeleted` arrives second and is a no-op.
            await delHold.open()
            await read1Hold.open()
            await until { model.threads.map(\.id) == [own.id, ana.id] && model.isIdleForTesting }
            #expect(client.reads.count == 2, "second path did not trigger an extra window re-read")
            #expect(model.threads.map(\.id) == [own.id, ana.id])
            #expect(model.threads[0].root.body == "keep me too")
        }
    }

    /// Codex round 51, item 5: opening a shared reply whose parent is outside the first page never
    /// places stale parent content after a newer Passport name removal on that parent has finished.
    @Test func row_c51_5_heldSharedReplyNeverShowsStaleParentAfterNameRemoval() async {
        let client = Client()
        let meMention = SiteCommentMention(accountID: "me", handle: "me", start: 0, length: 3, name: "Me")
        let parentWithMention = SiteComment(
            authorID: "a", handle: "ana", body: "@me on page 2", created: Date(), replyCount: 1, mentions: [meMention]
        )
        var parentWithoutMention = parentWithMention
        parentWithoutMention.mentions = []
        let sharedReply = SiteComment(authorID: "l", handle: "leo", body: "shared reply", created: Date())

        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.stored = [
            sharedReply.id: (sharedReply, parentWithMention),
            parentWithMention.id: (parentWithMention, nil),
        ]
        let replyStarted = ReadGate(), replyHold = ReadGate()
        client.holdNextOne(sharedReply.id, started: replyStarted, hold: replyHold, snapshotBeforeHold: true)

        let model = model(client, openAt: sharedReply.id)
        model.ownAccountID = { "me" }
        defer { model.close() }

        let loadTask = Task { await model.load() }
        await replyStarted.wait()

        // Passport removes our name from the absent parent; the window re-read reads fresh parent
        // and card reply while the initial `/one(reply)` is still held.
        client.stored[parentWithMention.id] = (parentWithoutMention, nil)
        client.stored[sharedReply.id] = (sharedReply, parentWithoutMention)
        model.nameRemoved(from: parentWithMention.id, account: "me")
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }

        // Release the older `/one(reply)` holding the stale parent with our mention.
        await replyHold.open()
        await loadTask.value
        await until { model.isIdleForTesting }
        #expect(model.threads.first?.id == parentWithMention.id)
        #expect(model.threads.first?.root.mentions.isEmpty == true, "parent shows current content without the removed name")
        #expect(model.threads.first?.replies.map(\.id) == [sharedReply.id])
        #expect(model.openedAt == sharedReply.id)
    }

    /// Codex round 51, item 6: a window re-read during an in-flight Like applies the server's
    /// truth without issuing a spurious Unlike, and when the single Like finishes the sheet settles
    /// with both the name removal and the like.
    @Test func row_c51_6_rereadDuringInFlightLikeKeepsUserIntentAndSendsOneRequest() async {
        let client = Client()
        let meMention = SiteCommentMention(accountID: "me", handle: "me", start: 0, length: 3, name: "Me")
        let mentioned = SiteComment(
            authorID: "a", handle: "ana", body: "@me look", created: Date(), likeCount: 0, isLiked: false, mentions: [meMention]
        )
        var afterNameRemoval = mentioned
        afterNameRemoval.mentions = []
        client.pages = [nil: SiteCommentsPage(comments: [mentioned])]
        client.stored = [mentioned.id: (afterNameRemoval, nil)]
        client.removeMyNameSucceeds = true
        let likeStarted = ReadGate(), likeHold = ReadGate()
        client.likeStarted = likeStarted
        client.likeHold = likeHold

        let model = model(client)
        model.ownAccountID = { "me" }
        defer { model.close() }
        await model.load()

        model.toggleLike(model.threads[0].root)
        await likeStarted.wait()
        #expect(model.threads[0].root.isLiked)
        #expect(model.threads[0].root.likeCount == 1)

        // Complete Remove My Name while Like is still in flight: its window re-read carries
        // `isLiked: false` (truth before Like settles) and removes the mention.
        model.removeMyName(from: model.threads[0].root)
        await until { model.windowReadsForTesting >= 1 && model.threads[0].root.mentions.isEmpty }
        #expect(model.threads[0].root.mentions.isEmpty, "window re-read applied the name removal")

        // Release the single Like request: no Unlike follows, and Like's server answer settles.
        client.likeStarted = nil
        client.likeHold = nil
        await likeHold.open()
        await until { model.threads[0].root.isLiked && model.isIdleForTesting }
        #expect(client.likes == [true], "only one Like request left")
        #expect(model.threads[0].root.isLiked)
        #expect(model.threads[0].root.likeCount == 1)
        #expect(model.threads[0].root.mentions.isEmpty)
    }

    /// Codex round 52, item 1: deleting your own comment offline reports a refusal, retries the
    /// window re-read while offline without discarding it, and restores the comment on reconnect.
    @Test func row_c52_1_offlineDeleteRefusalRetriesWindowReadUntilReconnect() async {
        let client = Client()
        let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "offline mine", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
        client.deleteWithinWindowOutcome = .notDeleted(.offline)

        let model = model(client)
        model.restoreRetry = .zero
        defer { model.close() }
        await model.load()
        #expect(model.threads.map(\.id) == [own.id, ana.id])

        // Go offline and tap Delete: refusal arrives, and window re-reads fail offline and retry.
        client.readError = .failed(.offline)
        model.delete(own)
        await until { model.toast != nil && client.reads.count >= 3 }
        #expect(!model.deleteRefused(own.id), "duplicate refusal event does not repeat toast")
        #expect(model.threads.map(\.id) == [ana.id], "still waiting to reconnect")

        // Reconnect without closing the sheet: the retrying window re-read restores the comment.
        client.readError = nil
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [own.id, ana.id], "reconnecting restores the refused comment")
        #expect(model.threads[0].root.body == "offline mine")
    }

    /// Codex round 52, item 2: if a root with surviving replies is deleted in another sheet and
    /// confirmed while this sheet's initial page load is still in flight, the settled sheet keeps
    /// the deleted placeholder and its surviving replies.
    @Test func row_c52_2_deleteConfirmedBeforeInitialPageKeepsDeletedRootPlaceholder() async {
        let client = Client()
        let parent = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "parent", created: Date(), replyCount: 1)
        var deletedParent = parent
        deletedParent.state = .deleted
        deletedParent.authorID = nil
        deletedParent.handle = nil
        deletedParent.body = ""
        deletedParent.isOwn = false
        client.pages = [nil: SiteCommentsPage(comments: [parent, sam])]
        client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [leo])]]

        let initialStarted = ReadGate(), initialHold = ReadGate()
        client.holdNextRead(cursor: nil, started: initialStarted, hold: initialHold, snapshotBeforeHold: true)

        let model = model(client)
        defer { model.close() }
        let loadTask = Task { await model.load() }
        await initialStarted.wait()

        // Another sheet deletes `parent` before the initial page returns; confirmation's window
        // re-read returns the deleted placeholder first.
        client.pages = [nil: SiteCommentsPage(comments: [deletedParent, sam])]
        model.deleteConfirmed(parent.id)
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].root.state == .deleted)

        // Release the stale initial page: generation check drops it and keeps the placeholder.
        await initialHold.open()
        await loadTask.value
        await until { model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [parent.id, sam.id], "deleted placeholder stays")
        #expect(model.threads[0].root.state == .deleted)
        #expect(model.threads[0].root.replyCount == 1)

        model.toggleReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[0].replies.map(\.id) == [leo.id], "surviving replies load under the placeholder")
    }

    /// Codex round 52, item 3: deleting a root with 21 replies whose first 20 authors are blocked
    /// (empty filtered first reply page with a continuation cursor) keeps the deleted placeholder
    /// and follows the cursor to the surviving visible reply.
    @Test func row_c52_3_deletingRootWithBlockedFirstReplyPageKeepsPlaceholderAndVisibleReply() async {
        let client = Client()
        let parent = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "parent", created: Date(), replyCount: 21)
        let visibleReply = SiteComment(authorID: "v", handle: "val", body: "reply 21", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [parent, sam])]
        // Production filters the 20 blocked replies on page 1 to `[]` while keeping cursor `"20"`.
        client.repliesByParent = [
            parent.id: [
                nil: SiteCommentsPage(comments: [], next: "20"),
                "20": SiteCommentsPage(comments: [visibleReply], next: nil),
            ],
        ]
        client.deleteWithinWindowOutcome = .deleted

        let model = model(client)
        defer { model.close() }
        await model.load()

        model.delete(parent)
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [parent.id, sam.id], "deleted placeholder stays despite filtered reply page")
        #expect(model.threads[0].root.state == .deleted)
        #expect(model.threads[0].root.replyCount == 21)

        // Expanding replies follows the empty first page's cursor to the 21st visible reply.
        model.toggleReplies(of: parent.id)
        await until { model.threads[0].replies.map(\.id) == [visibleReply.id] && model.isIdleForTesting }
        #expect(model.threads[0].replies.map(\.id) == [visibleReply.id])
        #expect(!model.threads[0].hasMoreReplies)

        // A later window re-read also follows the empty filtered reply page to reply 21.
        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.threads[0].root.state == .deleted)
        #expect(model.threads[0].replies.map(\.id) == [visibleReply.id])
    }

    /// Codex round 52, item 4: unblocking an author while the second (and final) filtered-empty
    /// page is in flight extends the window and re-reads page two on both top-level and reply paging.
    @Test func row_c52_4_unblockDuringHeldFinalPageExtendsWindowForTopAndReplies() async {
        // Top-level paging path.
        do {
            let client = Client()
            let robinRoot = SiteComment(authorID: "r", handle: "robin", body: "on page 2", created: Date())
            client.pages = [
                nil: SiteCommentsPage(comments: [ana], next: "p2"),
                "p2": SiteCommentsPage(comments: [], next: nil), // filtered empty while blocked
            ]
            let model = model(client)
            defer { model.close() }
            await model.load()
            #expect(model.threads.map(\.id) == [ana.id])
            #expect(model.hasMore)

            let p2Started = ReadGate(), p2Hold = ReadGate()
            client.holdNextRead(cursor: "p2", started: p2Started, hold: p2Hold, snapshotBeforeHold: true)
            model.loadMore()
            await p2Started.wait()

            // Unblock Robin before page 2 reaches the model; hold the unblock's window read.
            client.pages["p2"] = SiteCommentsPage(comments: [robinRoot], next: nil)
            let unblockStarted = ReadGate(), unblockHold = ReadGate()
            client.holdNextRead(cursor: nil, started: unblockStarted, hold: unblockHold, snapshotBeforeHold: false)
            model.friendsChanged(blocksChanged: ["r"])
            await unblockStarted.wait()

            // Deliver page 2 first, then the unblock refresh: the window extends to re-read page 2.
            await p2Hold.open()
            await unblockHold.open()
            await until { model.threads.map(\.id) == [ana.id, robinRoot.id] && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [ana.id, robinRoot.id], "unblocked author on page 2 appears")
            #expect(!model.hasMore)
        }

        // Reply paging path.
        do {
            let client = Client()
            let parent = SiteComment(authorID: "a", handle: "ana", body: "parent", created: Date(), replyCount: 2)
            let robinReply = SiteComment(authorID: "r", handle: "robin", body: "reply p2", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [parent])]
            client.repliesByParent = [
                parent.id: [
                    nil: SiteCommentsPage(comments: [leo], next: "r2"),
                    "r2": SiteCommentsPage(comments: [], next: nil), // filtered empty while blocked
                ],
            ]
            let model = model(client)
            defer { model.close() }
            await model.load()
            model.toggleReplies(of: parent.id)
            await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
            #expect(model.threads[0].replies.map(\.id) == [leo.id])
            #expect(model.threads[0].hasMoreReplies)

            let r2Started = ReadGate(), r2Hold = ReadGate()
            client.holdNextReply(parent: parent.id, cursor: "r2", started: r2Started, hold: r2Hold, snapshotBeforeHold: true)
            model.moreReplies(of: parent.id)
            await r2Started.wait()

            // Unblock Robin before reply page 2 reaches the model; hold the unblock's window read.
            client.repliesByParent[parent.id]?["r2"] = SiteCommentsPage(comments: [robinReply], next: nil)
            let unblockStarted = ReadGate(), unblockHold = ReadGate()
            client.holdNextRead(cursor: nil, started: unblockStarted, hold: unblockHold, snapshotBeforeHold: false)
            model.friendsChanged(blocksChanged: ["r"])
            await unblockStarted.wait()

            // Deliver reply page 2 first, then the unblock refresh: reply window extends to page 2.
            await r2Hold.open()
            await unblockHold.open()
            await until { model.threads[0].replies.map(\.id) == [leo.id, robinReply.id] && model.isIdleForTesting }
            #expect(model.threads[0].replies.map(\.id) == [leo.id, robinReply.id], "unblocked reply on page 2 appears")
            #expect(!model.threads[0].hasMoreReplies)
        }
    }

    /// Codex round 52, item 5: blocking a mentioned friend while a lost-answer Post's recovery
    /// window re-read is held discards the stale mention and settles to plain `@handle`.
    @Test func row_c52_5_blockingFriendWhileLostPostRecoveryReadIsHeldStripsMention() async {
        let client = Client()
        let postID = UUID()
        client.enqueueID(postID)
        let samMention = SiteCommentMention(accountID: "s", handle: "sam", start: 0, length: 4, name: "Sam")
        client.pages = [nil: SiteCommentsPage(comments: [ana], mentionsOn: true)]
        client.storeBeforePostFailure = true
        client.storedMentionsForNextPost = [samMention]
        client.postFailure = .offline

        var samBlocked = false
        let model = model(client)
        model.ownAccountID = { "me" }
        model.isBlocked = { samBlocked && $0.lowercased() == "s" }
        model.mentionFriends = {
            [Friend(id: "s", handle: "sam", name: "Sam", conversationID: "dm-s", isBlocked: samBlocked)]
        }
        defer { model.close() }
        await model.load()

        // Hold the recovery window re-read so it snapshots the pre-block row carrying Sam's mention.
        let recoveryStarted = ReadGate(), recoveryHold = ReadGate()
        client.holdNextRead(cursor: nil, started: recoveryStarted, hold: recoveryHold, snapshotBeforeHold: true)

        model.draft = "@sam hi"
        model.post()
        await recoveryStarted.wait()
        await until { model.postFailure == .offline }
        #expect(model.threads.map(\.id) == [ana.id], "failed post is absent from the sheet while recovery is held")

        // Block Sam while the failed post is absent: server strips Sam's mention.
        samBlocked = true
        var withoutMention = client.pages[nil]!.comments.first { $0.id == postID }!
        #expect(withoutMention.mentions == [samMention], "recovery read snapshotted the mention before the block")
        withoutMention.mentions = []
        client.pages = [nil: SiteCommentsPage(comments: [withoutMention, ana], mentionsOn: true)]
        model.friendsChanged(blocksChanged: ["s"])

        // Release the stale recovery read: superseded generation is dropped; newer read has plain `@sam`.
        await recoveryHold.open()
        await until { model.threads.map(\.id) == [postID, ana.id] && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [postID, ana.id])
        #expect(model.threads[0].root.body == "@sam hi")
        #expect(model.threads[0].root.mentions.isEmpty, "stale recovery read never restores blocked friend's mention")
        #expect(model.postFailure == nil)
        #expect(model.draft.isEmpty)
    }

    /// Codex round 52, item 6: opening a shared reply outside page 1 and removing our name from
    /// both its parent and the reply through Passport while the reply lookup is held settles with
    /// both names removed and the reply placed under its parent.
    @Test func row_c52_6_passportRemovalsOnParentAndReplyDuringHeldSharedReplyLookupConverge() async {
        let client = Client()
        let meMention = SiteCommentMention(accountID: "me", handle: "me", start: 0, length: 3, name: "Me")
        let parentWithMention = SiteComment(
            authorID: "a", handle: "ana", body: "@me parent", created: Date(), replyCount: 1, mentions: [meMention]
        )
        var parentWithoutMention = parentWithMention
        parentWithoutMention.mentions = []
        let replyWithMention = SiteComment(
            authorID: "l", handle: "leo", body: "@me reply", created: Date(), mentions: [meMention]
        )
        var replyWithoutMention = replyWithMention
        replyWithoutMention.mentions = []

        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.stored = [
            replyWithMention.id: (replyWithMention, parentWithMention),
            parentWithMention.id: (parentWithMention, nil),
        ]
        let replyStarted = ReadGate(), replyHold = ReadGate()
        client.holdNextOne(replyWithMention.id, started: replyStarted, hold: replyHold, snapshotBeforeHold: true)

        let model = model(client, openAt: replyWithMention.id)
        model.ownAccountID = { "me" }
        defer { model.close() }

        let loadTask = Task { await model.load() }
        await replyStarted.wait()

        // Remove our name from the parent first; hold the resulting window re-read.
        client.stored[parentWithMention.id] = (parentWithoutMention, nil)
        client.stored[replyWithMention.id] = (replyWithMention, parentWithoutMention)
        let firstWindowStarted = ReadGate(), firstWindowHold = ReadGate()
        client.holdNextRead(cursor: nil, started: firstWindowStarted, hold: firstWindowHold, snapshotBeforeHold: true)
        model.nameRemoved(from: parentWithMention.id, account: "me")
        await firstWindowStarted.wait()

        // Before that parent-removal read finishes, remove our name from the reply through Passport.
        client.stored[replyWithMention.id] = (replyWithoutMention, parentWithoutMention)
        model.nameRemoved(from: replyWithMention.id, account: "me")

        // Release both held reads: the coalesced newest window re-read places parent + reply with both names gone.
        await firstWindowHold.open()
        await replyHold.open()
        await loadTask.value
        await until { model.isIdleForTesting }
        #expect(model.threads.first?.id == parentWithMention.id, "parent is placed at top")
        #expect(model.threads.first?.root.mentions.isEmpty == true, "parent's name is removed")
        #expect(model.threads.first?.replies.map(\.id) == [replyWithMention.id], "shared reply is attached under its parent")
        #expect(model.threads.first?.replies.first?.mentions.isEmpty == true, "reply's name is removed")
        #expect(model.openedAt == replyWithMention.id, "opening target stays marked")
    }

    /// Codex round 53, item 1: a held window re-read from account A that lands after switching to
    /// account B (or signing out, with neither account having blocked friends) is dropped and shows
    /// nothing of A's ownership, likes, or visibility; the settled sheet equals B's window read.
    @Test func row_c53_1_aHeldReadFromAccountALandsAfterSwitchToBAndShowsNothingOfA() async {
        // Variant 1: switch from account A to account B.
        do {
            let client = Client()
            let aOwn = SiteComment(authorID: "a", handle: "alice", isOwn: true, body: "alice's", created: Date())
            let likedByA = SiteComment(authorID: "s", handle: "sam", body: "liked by A", created: Date(), likeCount: 1, isLiked: true)
            let onlyA = SiteComment(authorID: "x", handle: "xavier", body: "blocked by B", created: Date())
            let bOwn = SiteComment(authorID: "b", handle: "bob", isOwn: false, body: "bob's", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [aOwn, likedByA, onlyA, bOwn])]

            var currentID: String? = "a"
            let model = model(client, account: .signedIn(handle: "alice", hasConversations: true))
            model.ownAccountID = { currentID }
            defer { model.close() }
            await model.load()
            #expect(model.threads.map(\.id) == [aOwn.id, likedByA.id, onlyA.id, bOwn.id])
            #expect(model.threads[0].root.isOwn)
            #expect(model.threads[1].root.isLiked)

            // Hold a window re-read started while A is signed in (snapshotting A's view).
            let aStarted = ReadGate(), aHold = ReadGate()
            client.holdNextRead(cursor: nil, started: aStarted, hold: aHold, snapshotBeforeHold: true)
            model.nameRemoved(from: UUID(), account: "a")
            await aStarted.wait()

            // Switch to B: B does not own `aOwn`, has not liked `likedByA`, blocks `xavier`, owns `bOwn`.
            var aForB = aOwn; aForB.isOwn = false
            var samForB = likedByA; samForB.isLiked = false
            var bForB = bOwn; bForB.isOwn = true
            client.pages = [nil: SiteCommentsPage(comments: [aForB, samForB, bForB])]
            currentID = "b"
            model.accountChanged(.signedIn(handle: "bob", hasConversations: true))

            // Release A's held read: superseded generation drops A's read and settles to B's truth.
            await aHold.open()
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [aOwn.id, likedByA.id, bOwn.id], "nothing only A sees stays")
            #expect(!model.threads[0].root.isOwn, "no ownership of A")
            #expect(!model.threads[1].root.isLiked, "no filled heart from A")
            #expect(model.threads[2].root.isOwn, "B owns B's comment")
        }

        // Variant 2: sign out from account A with neither account having blocked friends.
        do {
            let client = Client()
            let aOwn = SiteComment(authorID: "a", handle: "alice", isOwn: true, body: "alice's", created: Date())
            let likedByA = SiteComment(authorID: "s", handle: "sam", body: "liked by A", created: Date(), likeCount: 1, isLiked: true)
            client.pages = [nil: SiteCommentsPage(comments: [aOwn, likedByA])]

            var currentID: String? = "a"
            let model = model(client, account: .signedIn(handle: "alice", hasConversations: true))
            model.ownAccountID = { currentID }
            defer { model.close() }
            await model.load()

            let aStarted = ReadGate(), aHold = ReadGate()
            client.holdNextRead(cursor: nil, started: aStarted, hold: aHold, snapshotBeforeHold: true)
            model.nameRemoved(from: UUID(), account: "a")
            await aStarted.wait()

            // Sign out while A's reread is held.
            var aOut = aOwn; aOut.isOwn = false
            var samOut = likedByA; samOut.isLiked = false
            client.pages = [nil: SiteCommentsPage(comments: [aOut, samOut])]
            currentID = nil
            model.accountChanged(.signedOut)

            await aHold.open()
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [aOwn.id, likedByA.id])
            #expect(!model.threads[0].root.isOwn, "held A read does not restore ownership after sign-out")
            #expect(!model.threads[1].root.isLiked, "held A read does not restore filled heart after sign-out")
        }
    }

    /// Codex round 53, item 3: Clear History discarding an unknown-outcome Delete cancels local
    /// pending-delete hiding in every open sheet and re-reads so the comment comes back.
    @Test func row_c53_3_clearHistoryCancelsPendingDeleteAndRestoresComment() async {
        let client = Client()
        let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "still on server", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [own, ana])]
        client.deleteWithinWindowOutcome = .pending

        var deleting: Set<UUID> = []
        let first = model(client)
        let second = model(client)
        first.isDeleting = { deleting.contains($0) }
        second.isDeleting = { deleting.contains($0) }
        defer { first.close(); second.close() }
        await first.load()
        await second.load()

        // First sheet taps Delete with an unknown outcome; both sheets hide `own`.
        deleting.insert(own.id)
        first.delete(own)
        second.deletingChanged(deleting)
        await until { first.threads.map(\.id) == [ana.id] && second.threads.map(\.id) == [ana.id] && first.isIdleForTesting }

        // Clear History empties pending deletes and publishes cancellation: both sheets restore `own`.
        deleting = []
        first.deletingChanged([])
        second.deletingChanged([])
        first.deletesCancelled([own.id])
        second.deletesCancelled([own.id])
        await until {
            first.threads.map(\.id) == [own.id, ana.id] && first.isIdleForTesting
                && second.threads.map(\.id) == [own.id, ana.id] && second.isIdleForTesting
        }
        #expect(first.threads.map(\.id) == [own.id, ana.id])
        #expect(second.threads.map(\.id) == [own.id, ana.id])
        #expect(first.toast == nil && second.toast == nil, "Clear History cancellation shows no error toast")

        // Subsequent window re-reads keep the comment visible.
        first.friendsChanged(blocksChanged: ["other"])
        await until { first.windowReadsForTesting >= 2 && first.isIdleForTesting }
        #expect(first.threads.map(\.id) == [own.id, ana.id])
    }

    /// Codex round 53, item 4: a delayed `.off` response on top-level or reply pagination is
    /// ignored once a newer window re-read has succeeded.
    @Test func row_c53_4_heldOffPaginationAnswersAreIgnoredAfterNewerReread() async {
        // Path A: top-level pagination off response held past a newer window re-read.
        do {
            let client = Client()
            client.pages = [
                nil: SiteCommentsPage(comments: [ana], next: "p2"),
                "p2": SiteCommentsPage(comments: [sam], next: nil),
            ]
            let model = model(client)
            defer { model.close() }
            await model.load()

            client.offCursor = "p2"
            let p2Started = ReadGate(), p2Hold = ReadGate()
            client.holdNextRead(cursor: "p2", started: p2Started, hold: p2Hold, snapshotBeforeHold: true)
            model.loadMore()
            await p2Started.wait()

            // Comments are enabled again and a newer window re-read completes cleanly while `p2` stays held (Codex round 54, item 4).
            client.offCursor = nil
            model.nameRemoved(from: ana.id, account: "me")
            await until { model.windowReadsForTesting >= 1 }
            #expect(model.windowReadsForTesting >= 1, "newer window re-read completed before releasing stale page")
            #expect(model.phase == .thread)

            // Release the stale off response: superseded generation is ignored.
            await p2Hold.open()
            await until { model.isIdleForTesting }
            #expect(model.isIdleForTesting)
            #expect(model.phase == .thread, "stale top-level off response never replaces the enabled thread")
            #expect(model.threads.map(\.id) == [ana.id])
        }

        // Path B: reply pagination state-changing failure (`.changed(.off)`) held past a newer re-read.
        do {
            let client = Client()
            let parent = SiteComment(authorID: "a", handle: "ana", body: "parent", created: Date(), replyCount: 2)
            client.pages = [nil: SiteCommentsPage(comments: [parent])]
            client.repliesByParent = [
                parent.id: [
                    nil: SiteCommentsPage(comments: [leo], next: "r2"),
                    "r2": SiteCommentsPage(comments: [sam], next: nil),
                ],
            ]
            let model = model(client)
            defer { model.close() }
            await model.load()
            model.toggleReplies(of: parent.id)
            await until { model.threads[0].didLoadReplies && model.isIdleForTesting }

            client.replyError = .changed(.off)
            let r2Started = ReadGate(), r2Hold = ReadGate()
            client.holdNextReply(parent: parent.id, cursor: "r2", started: r2Started, hold: r2Hold, snapshotBeforeHold: true)
            model.moreReplies(of: parent.id)
            await r2Started.wait()

            // Comments are enabled again and a newer window re-read completes cleanly while `r2` stays held (Codex round 54, item 4).
            client.replyError = nil
            model.nameRemoved(from: parent.id, account: "me")
            await until { model.windowReadsForTesting >= 1 }
            #expect(model.windowReadsForTesting >= 1, "newer window re-read completed before releasing stale reply page")
            #expect(model.phase == .thread)

            // Release the stale reply off response: superseded generation is ignored.
            await r2Hold.open()
            await until { model.isIdleForTesting }
            #expect(model.isIdleForTesting)
            #expect(model.phase == .thread, "stale reply off response never replaces the enabled thread")
            #expect(model.threads.map(\.id) == [parent.id])
            #expect(model.threads[0].replies.map(\.id) == [leo.id])
        }
    }

    /// Codex round 53, item 5: when page 1 is nonempty, page 2 has only blocked authors, and page 3
    /// is visible, reaching page 2 during a running window refresh continues through page 2 and
    /// loads page 3 instead of stalling on the same last visible row.
    @Test func row_c53_5_pagingDuringRefreshContinuesPastBlockedPageAfterNonemptyPage1() async {
        // Top-level paging path.
        do {
            let client = Client()
            let blockedComment = SiteComment(authorID: "r", handle: "robin", body: "blocked p2", created: Date())
            client.pages = [
                nil: SiteCommentsPage(comments: [ana], next: "p2"),
                "p2": SiteCommentsPage(comments: [blockedComment], next: "p3"),
                "p3": SiteCommentsPage(comments: [sam], next: nil),
            ]
            let model = model(client)
            model.isBlocked = { $0.lowercased() == "r" }
            model.mentionFriends = {
                [Friend(id: "r", handle: "robin", name: "Robin", conversationID: "dm-r", isBlocked: true)]
            }
            defer { model.close() }
            await model.load()
            #expect(model.threads.map(\.id) == [ana.id])

            // Start a window refresh and hold its page-1 read while the reader reaches page 2.
            let refreshStarted = ReadGate(), refreshHold = ReadGate()
            client.holdNextRead(cursor: nil, started: refreshStarted, hold: refreshHold, snapshotBeforeHold: false)
            model.nameRemoved(from: ana.id, account: "me")
            await refreshStarted.wait()

            model.loadMore()
            await until { client.reads.contains("p2") }
            for _ in 0..<20 { await Task.yield() }
            await refreshHold.open()
            await until { model.threads.map(\.id) == [ana.id, sam.id] && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [ana.id, sam.id], "refresh continues past blocked page 2 to load page 3")
            #expect(!model.hasMore)
        }

        // Reply paging path.
        do {
            let client = Client()
            let parent = SiteComment(authorID: "a", handle: "ana", body: "parent", created: Date(), replyCount: 3)
            let blockedReply = SiteComment(authorID: "r", handle: "robin", body: "blocked r2", created: Date())
            client.pages = [nil: SiteCommentsPage(comments: [parent])]
            client.repliesByParent = [
                parent.id: [
                    nil: SiteCommentsPage(comments: [leo], next: "r2"),
                    "r2": SiteCommentsPage(comments: [blockedReply], next: "r3"),
                    "r3": SiteCommentsPage(comments: [sam], next: nil),
                ],
            ]
            let model = model(client)
            model.isBlocked = { $0.lowercased() == "r" }
            model.mentionFriends = {
                [Friend(id: "r", handle: "robin", name: "Robin", conversationID: "dm-r", isBlocked: true)]
            }
            defer { model.close() }
            await model.load()
            model.toggleReplies(of: parent.id)
            await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
            #expect(model.threads[0].replies.map(\.id) == [leo.id])

            let refreshStarted = ReadGate(), refreshHold = ReadGate()
            client.holdNextRead(cursor: nil, started: refreshStarted, hold: refreshHold, snapshotBeforeHold: false)
            model.nameRemoved(from: parent.id, account: "me")
            await refreshStarted.wait()

            model.moreReplies(of: parent.id)
            await until { client.replyReads.contains("r2") }
            for _ in 0..<20 { await Task.yield() }
            await refreshHold.open()
            await until { model.threads[0].replies.map(\.id) == [leo.id, sam.id] && model.isIdleForTesting }
            #expect(model.threads[0].replies.map(\.id) == [leo.id, sam.id], "reply refresh continues past blocked page 2 to page 3")
            #expect(!model.threads[0].hasMoreReplies)
        }
    }

    /// Codex round 53, item 6: when a mentioned Post succeeds remotely with a lost response and the
    /// writer retries unchanged while recovery is in flight, recovery completing during the retry's
    /// daily-count lookup clears the retry without allocating a new id or sending a second Post.
    @Test func row_c53_6_mentionedRetryDuringRecoveryCountLookupSendsNoSecondPost() async {
        let client = Client()
        let postID = UUID()
        client.enqueueID(postID)
        let robinID = "00000000-0000-7000-8000-000000000002"
        let robinFriend = Friend(id: robinID, handle: "robin", name: "Robin García", conversationID: "dm-r")
        let robinMention = SiteCommentMention(accountID: robinID, handle: "robin", start: 3, length: 6, name: "Robin García")
        client.pages = [nil: SiteCommentsPage(comments: [ana], mentionsOn: true)]
        client.storeBeforePostFailure = true
        client.storedMentionsForNextPost = [robinMention]
        client.postFailure = .offline

        let model = model(client)
        model.ownAccountID = { "me" }
        model.mentionFriends = { [robinFriend] }
        defer { model.close() }
        await model.load()

        let field = model.field
        let cf = CommentFriend(accountID: robinID, handle: "robin", name: "Robin García")
        let text = "hi Robin García"
        let range = (text as NSString).range(of: "Robin García")
        field.setText(text, tokens: [CommentToken(range: range, friend: cf)])
        field.onChange(field.text)

        // First post stores on the server then loses its response; hold the recovery window re-read.
        let recoveryStarted = ReadGate(), recoveryHold = ReadGate()
        client.holdNextRead(cursor: nil, started: recoveryStarted, hold: recoveryHold, snapshotBeforeHold: false)
        model.post()
        await recoveryStarted.wait()
        await until { model.postFailure == .offline && !model.isPosting }
        #expect(client.posts.map(\.id) == [postID])

        // Retry unchanged while recovery is still held, pausing inside the daily-count lookup.
        client.postFailure = nil
        let countsStarted = ReadGate(), countsHold = ReadGate()
        model.mentionCounts = { _, _ in
            await countsStarted.open()
            await countsHold.wait()
            return [:]
        }
        model.post()
        await countsStarted.wait()

        // Recovery completes during the count lookup, finding `postID` stored and clearing `failedPost`.
        await recoveryHold.open()
        await until {
            model.threads.first?.id == postID && model.threads.first?.root.isPending == false && model.postFailure == nil
        }

        // Resume the retry from the count lookup: must not allocate a new id or send a second Post.
        await countsHold.open()
        await until { !model.isPosting && model.isIdleForTesting }
        #expect(client.posts.map(\.id) == [postID], "no second Post after recovery confirmed the retry id")
        #expect(model.threads.map(\.id) == [postID, ana.id])
        #expect(model.postFailure == nil)
        #expect(model.draft.isEmpty)
    }

    /// Codex round 54, item 2: a non-identity `hasConversations` change while a Like is in flight
    /// preserves rollback state, and a `.gone` answer still triggers the window re-read and
    /// removes the deleted comment.
    @Test func row_c54_2_hasConversationsChangeDuringLikeWhoseAnswerIsGoneRemovesComment() async {
        // Variant 1: `.gone` answer after `hasConversations` flips removes the deleted comment.
        do {
            let client = Client()
            client.pages = [nil: SiteCommentsPage(comments: [ana, sam])]
            client.likeFailure = .changed(.gone)
            let likeStarted = ReadGate(), likeHold = ReadGate()
            client.likeStarted = likeStarted
            client.likeHold = likeHold

            let model = model(client, account: .signedIn(handle: "me", hasConversations: false))
            model.ownAccountID = { "me" }
            defer { model.close() }
            await model.load()
            #expect(model.threads.map(\.id) == [ana.id, sam.id])

            model.toggleLike(sam)
            await likeStarted.wait()

            // Receive the first Messages conversation while the Like request is outstanding.
            client.pages = [nil: SiteCommentsPage(comments: [ana])]
            model.accountChanged(.signedIn(handle: "me", hasConversations: true))
            #expect(model.windowReadsForTesting == 0, "non-identity change does not re-read")

            // Release the `.gone` answer: window re-read removes `sam`.
            client.likeStarted = nil
            client.likeHold = nil
            await likeHold.open()
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.windowReadsForTesting >= 1)
            #expect(model.threads.map(\.id) == [ana.id], "deleted comment leaves the sheet")
            #expect(model.toast == Toast.line(SiteCommentsWording.gone))
        }

        // Variant 2: offline Like failure after `hasConversations` flips still rolls back the heart.
        do {
            let client = Client()
            client.pages = [nil: SiteCommentsPage(comments: [ana])]
            client.likeFailure = .offline
            let likeStarted = ReadGate(), likeHold = ReadGate()
            client.likeStarted = likeStarted
            client.likeHold = likeHold

            let model = model(client, account: .signedIn(handle: "me", hasConversations: false))
            model.ownAccountID = { "me" }
            defer { model.close() }
            await model.load()

            model.toggleLike(ana)
            await likeStarted.wait()
            #expect(model.threads[0].root.isLiked)

            model.accountChanged(.signedIn(handle: "me", hasConversations: true))
            client.likeStarted = nil
            client.likeHold = nil
            await likeHold.open()
            await until { model.isIdleForTesting }
            #expect(!model.threads[0].root.isLiked, "rollback state survives non-identity change")
            #expect(model.threads[0].root.likeCount == 0)
        }
    }

    /// Codex round 54, item 3: opening a card at reply 45 of 50, loading the first 20 replies,
    /// triggering a window re-read, and tapping More Replies twice settles to server order 1–50.
    @Test func row_c54_3_cardPinnedReply45Of50StaysInServerOrderAcrossRereadAndMoreReplies() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = SiteComment(authorID: "a", handle: "ana", body: "root", created: base, replyCount: 50)
        let replies = (1...50).map { i in
            SiteComment(authorID: "u\(i)", handle: "u\(i)", body: "reply \(i)", created: base.addingTimeInterval(TimeInterval(i)))
        }
        let target = replies[44] // reply 45 of 50
        client.pages = [nil: SiteCommentsPage(comments: [parent])]
        client.repliesByParent = [
            parent.id: [
                nil: SiteCommentsPage(comments: Array(replies[0..<20]), next: "20"),
                "20": SiteCommentsPage(comments: Array(replies[20..<40]), next: "40"),
                "40": SiteCommentsPage(comments: Array(replies[40..<50]), next: nil),
            ],
        ]
        client.stored = [target.id: (target, parent), parent.id: (parent, nil)]

        let model = model(client, openAt: target.id)
        defer { model.close() }
        await model.load()
        #expect(model.threads.first?.id == parent.id)
        #expect(model.threads[0].replies.map(\.id) == [target.id])
        #expect(model.threads[0].earlierReplies == 49)

        // Load the first 20 replies, then trigger a window re-read.
        model.moreReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[0].didLoadReplies && model.isIdleForTesting)
        #expect(model.threads[0].hasMoreReplies)

        model.nameRemoved(from: parent.id, account: "me")
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting, "window re-read completed before checking order (Codex round 55, item 5)")
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [target.id])

        // Tap More Replies twice: pinned reply 45 stays after 1–40, then settles into 1–50.
        model.moreReplies(of: parent.id)
        await until { model.threads[0].replies.count == 41 && model.isIdleForTesting }
        #expect(model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<40].map(\.id) + [target.id])
        #expect(model.threads[0].hasMoreReplies)

        model.moreReplies(of: parent.id)
        await until { model.threads[0].replies.count == 50 && model.isIdleForTesting }
        #expect(model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies.map(\.id), "settled order matches a fresh read 1–50")
        #expect(!model.threads[0].hasMoreReplies)
    }

    /// Codex round 54, item 5 / round 55, items 1 & 5: posting a reply under a root with 40 existing
    /// replies while only the first 20 are loaded keeps the confirmed reply locally across re-reads
    /// without seeking, and drops the local copy once paging reaches it.
    @Test func row_c54_5_confirmedReplyInLongThreadStaysVisibleAfterReread() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = SiteComment(authorID: "a", handle: "ana", body: "root", created: base, replyCount: 40)
        let replies = (1...40).map { i in
            SiteComment(authorID: "u\(i)", handle: "u\(i)", body: "reply \(i)", created: base.addingTimeInterval(TimeInterval(i)))
        }
        client.pages = [nil: SiteCommentsPage(comments: [parent])]
        client.repliesByParent = [
            parent.id: [
                nil: SiteCommentsPage(comments: Array(replies[0..<20]), next: "20"),
                "20": SiteCommentsPage(comments: Array(replies[20..<40]), next: nil),
            ],
        ]

        let model = model(client)
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[0].didLoadReplies && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id))
        #expect(model.threads[0].hasMoreReplies)

        let postedID = UUID()
        client.enqueueID(postedID)
        model.reply(to: model.threads[0].root)
        model.draft = "reply 41"
        model.post()
        await until { !model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(!model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [postedID], "confirmed reply stays visible after re-read")
        #expect(model.threads[0].replies.last?.isPending == false)
        #expect(model.threads[0].replies.last?.body == "reply 41")
        #expect(model.threads[0].hasMoreReplies)

        // A later window re-read keeps the confirmed reply visible until paging reaches it.
        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [postedID])

        // Paging through the remaining replies settles into server order without duplicating `postedID`.
        model.moreReplies(of: parent.id)
        await until { model.threads[0].replies.count == 41 && model.isIdleForTesting }
        #expect(model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies.map(\.id) + [postedID])

        model.moreReplies(of: parent.id)
        await until { !model.threads[0].hasMoreReplies && model.isIdleForTesting }
        #expect(!model.threads[0].hasMoreReplies && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies.map(\.id) + [postedID])
    }

    /// Codex round 55, item 1: posting reply 1,001 under a 1,000-reply thread with only the first
    /// page loaded keeps the confirmed reply visible across window re-reads without a 50-page seek.
    @Test func row_c55_1_reply1001Under1000ReplyThreadStaysVisibleAfterReread() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = SiteComment(authorID: "a", handle: "ana", body: "long root", created: base, replyCount: 1000)
        let replies = (1...1000).map { i in
            SiteComment(authorID: "u\(i)", handle: "u\(i)", body: "reply \(i)", created: base.addingTimeInterval(TimeInterval(i)))
        }
        var replyPages: [String?: SiteCommentsPage] = [:]
        for pageIndex in 0..<50 {
            let start = pageIndex * 20
            let key: String? = pageIndex == 0 ? nil : "\(start)"
            let next: String? = pageIndex == 49 ? nil : "\(start + 20)"
            replyPages[key] = SiteCommentsPage(comments: Array(replies[start..<(start + 20)]), next: next)
        }
        client.pages = [nil: SiteCommentsPage(comments: [parent])]
        client.repliesByParent = [parent.id: replyPages]

        let model = model(client)
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[0].didLoadReplies && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id))

        let postedID = UUID()
        client.enqueueID(postedID)
        model.reply(to: model.threads[0].root)
        model.draft = "reply 1001"
        model.post()
        await until { !model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(!model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [postedID])
        #expect(model.threads[0].replies.last?.isPending == false)
        #expect(model.threads[0].replies.last?.body == "reply 1001")
        #expect(model.threads[0].hasMoreReplies)
        #expect(client.replyReads.count == 2, "only loaded page 1 was read initially and on re-read")

        // A later window re-read still keeps reply 1,001 visible.
        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [postedID])
        #expect(model.threads[0].replies.last?.isPending == false)
    }

    /// Codex round 55, item 2: posting under parent A while holding its re-read, then posting under
    /// parent B keeps both confirmed replies visible when the coalesced replacement re-read lands.
    @Test func row_c55_2_twoParentsHeldFirstRereadKeepsBothConfirmedReplies() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parentA = SiteComment(authorID: "a", handle: "ana", body: "root A", created: base, replyCount: 40)
        let parentB = SiteComment(authorID: "b", handle: "ben", body: "root B", created: base.addingTimeInterval(1), replyCount: 40)
        let repliesA = (1...40).map { i in
            SiteComment(authorID: "ua\(i)", handle: "ua\(i)", body: "A \(i)", created: base.addingTimeInterval(TimeInterval(i)))
        }
        let repliesB = (1...40).map { i in
            SiteComment(authorID: "ub\(i)", handle: "ub\(i)", body: "B \(i)", created: base.addingTimeInterval(TimeInterval(i)))
        }
        client.pages = [nil: SiteCommentsPage(comments: [parentA, parentB])]
        client.repliesByParent = [
            parentA.id: [
                nil: SiteCommentsPage(comments: Array(repliesA[0..<20]), next: "20"),
                "20": SiteCommentsPage(comments: Array(repliesA[20..<40]), next: nil),
            ],
            parentB.id: [
                nil: SiteCommentsPage(comments: Array(repliesB[0..<20]), next: "20"),
                "20": SiteCommentsPage(comments: Array(repliesB[20..<40]), next: nil),
            ],
        ]

        let model = model(client)
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parentA.id)
        model.toggleReplies(of: parentB.id)
        await until { model.threads[0].didLoadReplies && model.threads[1].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[0].didLoadReplies && model.threads[1].didLoadReplies && model.isIdleForTesting)

        // Hold the first post's window re-read so post B supersedes it while in flight.
        let firstRereadStarted = ReadGate(), firstRereadHold = ReadGate()
        client.holdNextRead(cursor: nil, started: firstRereadStarted, hold: firstRereadHold, snapshotBeforeHold: false)

        let postedA = UUID()
        client.enqueueID(postedA)
        model.reply(to: model.threads[0].root)
        model.draft = "reply A 41"
        model.post()
        await firstRereadStarted.wait()
        await until { !model.isPosting }
        #expect(!model.isPosting)

        let postedB = UUID()
        client.enqueueID(postedB)
        model.reply(to: model.threads[1].root)
        model.draft = "reply B 41"
        model.post()
        await until { !model.isPosting && client.posts.count == 2 }
        #expect(!model.isPosting && client.posts.count == 2)

        await firstRereadHold.open()
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == repliesA[0..<20].map(\.id) + [postedA], "parent A keeps its confirmed reply")
        #expect(model.threads[0].replies.last?.isPending == false)
        #expect(model.threads[1].replies.map(\.id) == repliesB[0..<20].map(\.id) + [postedB], "parent B keeps its confirmed reply")
        #expect(model.threads[1].replies.last?.isPending == false)

        // A follow-up re-read keeps both confirmed replies visible.
        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == repliesA[0..<20].map(\.id) + [postedA])
        #expect(model.threads[1].replies.map(\.id) == repliesB[0..<20].map(\.id) + [postedB])
    }

    /// Codex round 55, item 3: when a nonfriend's root moves beyond the loaded top-level pages
    /// while our reply posts, both the parent snapshot and confirmed reply stay visible after the
    /// loaded rows, then move into the parent's server position once paging reaches it.
    @Test func row_c55_3_parentMovingPastLoadedPagesKeepsParentAndConfirmedReply() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let other = SiteComment(authorID: "o", handle: "otto", body: "top", created: base)
        let parent = SiteComment(authorID: "a", handle: "ana", body: "boundary parent", created: base.addingTimeInterval(1), replyCount: 1)
        let newerRoot = SiteComment(authorID: "n", handle: "nora", body: "newer root", created: base.addingTimeInterval(2))
        client.pages = [
            nil: SiteCommentsPage(comments: [other, parent], next: "p2"),
            "p2": SiteCommentsPage(comments: [sam], next: nil),
        ]
        client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [leo], next: nil)]]

        let model = model(client)
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads[1].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[1].didLoadReplies && model.isIdleForTesting)

        // Hold Post so a newer top-level comment shifts `parent` onto page 2 before the re-read.
        let postStarted = ReadGate(), postHold = ReadGate()
        client.postStarted = postStarted
        client.postHold = postHold
        let postedID = UUID()
        client.enqueueID(postedID)
        model.reply(to: model.threads[1].root)
        model.draft = "reply across boundary"
        model.post()
        await postStarted.wait()

        client.pages = [
            nil: SiteCommentsPage(comments: [newerRoot, other], next: "p2"),
            "p2": SiteCommentsPage(comments: [parent, sam], next: nil),
        ]
        client.postStarted = nil
        client.postHold = nil
        await postHold.open()

        await until { !model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(!model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting)
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id, parent.id], "absent parent snapshot shows after loaded rows")
        #expect(model.threads[2].replies.map(\.id) == [postedID], "confirmed reply stays visible under parent snapshot")
        #expect(model.threads[2].replies[0].isPending == false)
        #expect(model.threads[2].earlierReplies == 1)

        // Paging to page 2 moves `parent` into its server position before `sam`, then loading its
        // replies settles to server truth and drops the local copy.
        model.loadMore()
        await until { !model.hasMore && model.isIdleForTesting }
        #expect(!model.hasMore && model.isIdleForTesting)
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id, parent.id, sam.id])
        #expect(model.threads[2].replies.map(\.id) == [postedID])

        model.moreReplies(of: parent.id)
        await until { model.threads[2].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[2].didLoadReplies && model.isIdleForTesting)
        #expect(model.threads[2].replies.map(\.id) == [leo.id, postedID])

        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id, parent.id, sam.id])
        #expect(model.threads[2].replies.map(\.id) == [leo.id, postedID])
    }

    /// Codex round 55, item 4 / independent round 49, item 1: opening a card for a reply whose
    /// parent is on top-level page 2 and whose reply is on reply page 2 resolves each pinned
    /// position independently when paging reaches them, in either order.
    @Test func row_c55_4_cardPinnedParentOnPageTwoMovesToServerPosition() async {
        func makeFixture() -> (Client, SiteComment, SiteComment, SiteComment, SiteComment, [SiteComment], SiteComment) {
            let client = Client()
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let page1Root = SiteComment(authorID: "p1", handle: "pat", body: "page 1", created: base)
            let beforeParent = SiteComment(authorID: "b1", handle: "ben", body: "page 2 first", created: base.addingTimeInterval(1))
            let parent = SiteComment(authorID: "a", handle: "ana", body: "page 2 parent", created: base.addingTimeInterval(2), replyCount: 25)
            let afterParent = SiteComment(authorID: "a2", handle: "ari", body: "page 2 last", created: base.addingTimeInterval(3))
            let replies = (1...25).map { i in
                SiteComment(authorID: "u\(i)", handle: "u\(i)", body: "reply \(i)", created: base.addingTimeInterval(TimeInterval(10 + i)))
            }
            let target = replies[24]
            client.pages = [
                nil: SiteCommentsPage(comments: [page1Root], next: "p2"),
                "p2": SiteCommentsPage(comments: [beforeParent, parent, afterParent], next: nil),
            ]
            client.repliesByParent = [
                parent.id: [
                    nil: SiteCommentsPage(comments: Array(replies[0..<20]), next: "20"),
                    "20": SiteCommentsPage(comments: Array(replies[20..<25]), next: nil),
                ],
            ]
            client.stored = [target.id: (target, parent), parent.id: (parent, nil)]
            return (client, page1Root, beforeParent, parent, afterParent, replies, target)
        }

        // Order 1: top-level page 2 loads first, moving the parent, then reply pages 1–2 resolve the reply.
        do {
            let (client, page1Root, beforeParent, parent, afterParent, replies, target) = makeFixture()
            let model = model(client, openAt: target.id)
            defer { model.close() }
            await model.load()
            #expect(model.threads.map(\.id) == [parent.id, page1Root.id], "parent starts pinned at top")
            #expect(model.threads[0].replies.map(\.id) == [target.id])
            #expect(model.threads[0].earlierReplies == 24)

            model.loadMore()
            await until { !model.hasMore && model.isIdleForTesting }
            #expect(!model.hasMore && model.isIdleForTesting)
            #expect(model.threads.map(\.id) == [page1Root.id, beforeParent.id, parent.id, afterParent.id], "parent moves into its page-2 server position")
            #expect(model.threads[2].replies.map(\.id) == [target.id], "pinned reply stays attached")

            model.moreReplies(of: parent.id)
            await until { model.threads[2].didLoadReplies && model.isIdleForTesting }
            #expect(model.threads[2].didLoadReplies && model.isIdleForTesting)
            #expect(model.threads[2].replies.map(\.id) == replies[0..<20].map(\.id) + [target.id])

            model.moreReplies(of: parent.id)
            await until { model.threads[2].replies.count == 25 && model.isIdleForTesting }
            #expect(model.isIdleForTesting)
            #expect(model.threads[2].replies.map(\.id) == replies.map(\.id))
            #expect(!model.threads[2].hasMoreReplies)

            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting)
            #expect(model.threads.map(\.id) == [page1Root.id, beforeParent.id, parent.id, afterParent.id])
            #expect(model.threads[2].replies.map(\.id) == replies.map(\.id))
        }

        // Order 2: reply pages 1–2 resolve the reply first, then top-level page 2 still moves the parent.
        do {
            let (client, page1Root, beforeParent, parent, afterParent, replies, target) = makeFixture()
            let model = model(client, openAt: target.id)
            defer { model.close() }
            await model.load()
            #expect(model.threads.map(\.id) == [parent.id, page1Root.id])

            model.moreReplies(of: parent.id)
            await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
            #expect(model.threads[0].didLoadReplies && model.isIdleForTesting)
            #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [target.id])

            model.moreReplies(of: parent.id)
            await until { model.threads[0].replies.count == 25 && model.isIdleForTesting }
            #expect(model.isIdleForTesting)
            #expect(model.threads[0].replies.map(\.id) == replies.map(\.id))

            model.loadMore()
            await until { !model.hasMore && model.isIdleForTesting }
            #expect(!model.hasMore && model.isIdleForTesting)
            #expect(model.threads.map(\.id) == [page1Root.id, beforeParent.id, parent.id, afterParent.id], "parent still moves after reply already settled")
            #expect(model.threads[2].replies.map(\.id) == replies.map(\.id))
        }
    }

    /// Opening at a reply whose parent is or is not on the first page keeps exactly one row for
    /// that reply across the initial load and following window re-reads, with `openedAt` set to it.
    @Test func openingAtAReplyKeepsOneRowAndOpenedAtAcrossWindowRereads() async {
        func rows(matching id: UUID, in threads: [SiteCommentThread]) -> [SiteComment] {
            threads.flatMap { [$0.root] + $0.replies }.filter { $0.id == id }
        }

        // Case 1: parent is on the first page.
        do {
            let client = Client()
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let parent = SiteComment(authorID: "a", handle: "ana", body: "page 1 parent", created: base, replyCount: 2)
            let earlier = SiteComment(authorID: "e", handle: "eli", body: "earlier reply", created: base.addingTimeInterval(1))
            let target = SiteComment(authorID: "l", handle: "leo", body: "target reply", created: base.addingTimeInterval(2))
            client.pages = [nil: SiteCommentsPage(comments: [parent, sam])]
            client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [earlier, target])]]
            client.stored = [target.id: (target, parent), parent.id: (parent, nil)]

            let model = model(client, openAt: target.id)
            defer { model.close() }
            await model.load()
            #expect(model.openedAt == target.id)
            let initial = rows(matching: target.id, in: model.threads)
            #expect(initial.count == 1)
            #expect(initial.first?.body == "target reply")

            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting)
            #expect(model.openedAt == target.id)
            let afterReread = rows(matching: target.id, in: model.threads)
            #expect(afterReread.count == 1)
            #expect(afterReread.first?.body == "target reply")

            model.moreReplies(of: parent.id)
            await until { model.threads.first { $0.id == parent.id }?.didLoadReplies == true && model.isIdleForTesting }
            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
            #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
            #expect(model.openedAt == target.id)
            let afterReplies = rows(matching: target.id, in: model.threads)
            #expect(afterReplies.count == 1)
            #expect(afterReplies.first?.body == "target reply")
        }

        // Case 2: parent is not on the first page.
        do {
            let client = Client()
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let parent = SiteComment(authorID: "a", handle: "ana", body: "page 2 parent", created: base, replyCount: 2)
            let earlier = SiteComment(authorID: "e", handle: "eli", body: "earlier reply", created: base.addingTimeInterval(1))
            let target = SiteComment(authorID: "l", handle: "leo", body: "target reply off page 1", created: base.addingTimeInterval(2))
            client.pages = [
                nil: SiteCommentsPage(comments: [sam], next: "p2"),
                "p2": SiteCommentsPage(comments: [parent], next: nil),
            ]
            client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [earlier, target])]]
            client.stored = [target.id: (target, parent), parent.id: (parent, nil)]

            let model = model(client, openAt: target.id)
            defer { model.close() }
            await model.load()
            #expect(model.openedAt == target.id)
            let initial = rows(matching: target.id, in: model.threads)
            #expect(initial.count == 1)
            #expect(initial.first?.body == "target reply off page 1")

            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting)
            #expect(model.openedAt == target.id)
            let afterReread = rows(matching: target.id, in: model.threads)
            #expect(afterReread.count == 1)
            #expect(afterReread.first?.body == "target reply off page 1")

            model.moreReplies(of: parent.id)
            await until { model.threads.first { $0.id == parent.id }?.didLoadReplies == true && model.isIdleForTesting }
            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
            #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
            #expect(model.openedAt == target.id)
            let afterReplies = rows(matching: target.id, in: model.threads)
            #expect(afterReplies.count == 1)
            #expect(afterReplies.first?.body == "target reply off page 1")
        }
    }

    /// Opening at a target that the first page does not hold keeps the target and page-1 rows
    /// visible (never blanking to `.loading`) through every trigger the Passport hand-over can
    /// cause: a `nameRemoved` window re-read, an unchanged-identity `accountChanged` refresh, and
    /// a repeated `loadIfNeeded()`.
    @Test func openingAtOffPageTargetKeepsTargetAndFirstPageRowsThroughPassportRereads() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let target = SiteComment(authorID: "j", handle: "jules", body: "target off page 1", created: base)
        client.pages = [
            nil: SiteCommentsPage(comments: [ana, sam], next: "p2"),
            "p2": SiteCommentsPage(comments: [target], next: nil),
        ]
        client.stored = [target.id: (target, nil)]

        let model = model(client, account: .signedIn(handle: "me", hasConversations: false), openAt: target.id)
        model.ownAccountID = { "me" }
        defer { model.close() }

        await model.loadIfNeeded()
        #expect(model.phase == .thread)
        #expect(!model.replacesPreviousState, "initial arrival from loading has no outgoing state delay")
        #expect(model.openedAt == target.id)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

        // Re-running `loadIfNeeded()` never resets an already-loaded sheet to `.loading`.
        await model.loadIfNeeded()
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

        // Passport name removal event triggers a window re-read; rows stay visible while it is out
        // and both target and page-1 rows remain after it lands.
        let rereadStarted = ReadGate(), rereadHold = ReadGate()
        client.holdNextRead(cursor: nil, started: rereadStarted, hold: rereadHold, snapshotBeforeHold: false)
        model.nameRemoved(from: target.id, account: "me")
        await rereadStarted.wait()
        #expect(model.phase == .thread, "re-read keeps the thread phase while in flight")
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id], "re-read keeps current rows while in flight")
        await rereadHold.open()
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting)
        #expect(model.phase == .thread)
        #expect(model.openedAt == target.id)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

        // Account update with unchanged identity (e.g. `hasConversations` flips) keeps target and page-1 rows.
        model.accountChanged(.signedIn(handle: "me", hasConversations: true))
        #expect(model.phase == .thread)
        #expect(model.openedAt == target.id)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

        // A subsequent Passport name removal for another comment still preserves target and page-1 rows.
        model.nameRemoved(from: UUID(), account: "me")
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.phase == .thread)
        #expect(model.openedAt == target.id)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

        #if DEBUG
        let fixtureTarget = UUID(uuidString: "00000000-0000-7000-8000-0000000000CC")!
        let fixture = SiteCommentsFixtures.model(
            for: .shared, host: "nytimes.com", openAt: fixtureTarget, fixedTarget: fixtureTarget
        )
        defer { fixture.close() }
        await fixture.loadIfNeeded()
        #expect(fixture.phase == .thread)
        #expect(fixture.openedAt == fixtureTarget)
        #expect(fixture.threads.contains { $0.id == fixtureTarget })
        let initialIDs = fixture.threads.map(\.id)
        fixture.nameRemoved(from: fixtureTarget, account: SiteCommentsFixtures.account(1))
        await until { fixture.windowReadsForTesting >= 1 && fixture.isIdleForTesting }
        #expect(fixture.phase == .thread)
        #expect(fixture.openedAt == fixtureTarget)
        #expect(fixture.threads.map(\.id) == initialIDs)
        #endif
    }

    /// Codex round 56, item 1: an `.off` action answer followed by a transient read failure keeps
    /// the displayed window, kept posts and card target and retries with backoff until answered.
    @Test func row_c56_1_offActionFollowedByTransientReadFailureKeepsWindowAndRetries() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let cardComment = SiteComment(authorID: "c", handle: "clara", body: "opened from card", created: base)
        let parent = SiteComment(authorID: "a", handle: "ana", body: "root", created: base.addingTimeInterval(1), replyCount: 25)
        let replies = (1...25).map { i in
            SiteComment(authorID: "u\(i)", handle: "u\(i)", body: "reply \(i)", created: base.addingTimeInterval(TimeInterval(10 + i)))
        }
        client.pages = [
            nil: SiteCommentsPage(comments: [parent, sam], next: "p2"),
            "p2": SiteCommentsPage(comments: [cardComment], next: nil),
        ]
        client.repliesByParent = [
            parent.id: [
                nil: SiteCommentsPage(comments: Array(replies[0..<20]), next: "20"),
                "20": SiteCommentsPage(comments: Array(replies[20..<25]), next: nil),
            ],
        ]
        client.stored = [cardComment.id: (cardComment, nil)]

        let model = model(client, openAt: cardComment.id)
        model.restoreRetry = .zero
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads[1].didLoadReplies && model.isIdleForTesting }

        let postedID = UUID()
        client.enqueueID(postedID)
        model.reply(to: model.threads[1].root)
        model.draft = "kept reply"
        model.post()
        await until { !model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [cardComment.id, parent.id, sam.id])
        #expect(model.threads[1].replies.last?.id == postedID)
        #expect(model.openedAt == cardComment.id)

        // Action answers `.off`, then reads fail transiently: window, kept post and card target stay while retrying.
        client.likeFailure = .changed(.off)
        client.readError = .failed(.offline)
        let readsBefore = client.reads.count
        let windowReadsBefore = model.windowReadsForTesting
        model.toggleLike(sam)
        await until { client.reads.count >= readsBefore + 2 }
        #expect(model.phase == .thread, "transient read failure after .off keeps the thread")
        #expect(model.threads.map(\.id) == [cardComment.id, parent.id, sam.id], "rows and card target stay")
        #expect(model.threads[1].replies.last?.id == postedID, "kept post stays")
        #expect(model.openedAt == cardComment.id)
        #expect(!model.isIdleForTesting, "window retry loop stays active")

        // When the server answers with the thread still on, the retry refreshes and preserves everything.
        client.readError = nil
        await until { model.windowReadsForTesting > windowReadsBefore && model.isIdleForTesting }
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [cardComment.id, parent.id, sam.id])
        #expect(model.threads[1].replies.last?.id == postedID)
        #expect(model.openedAt == cardComment.id)

        // A second `.off` action with a transient failure that later answers `.off(.optedOut)` settles to off.
        client.readError = .failed(.server)
        let readsBeforeOff = client.reads.count
        model.toggleLike(sam)
        await until { client.reads.count >= readsBeforeOff + 2 }
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [cardComment.id, parent.id, sam.id])

        client.readError = .off(.optedOut)
        await until { model.phase == .off(.optedOut) && model.isIdleForTesting }
        #expect(model.phase == .off(.optedOut))
        #expect(model.threads.isEmpty)
    }

    /// Codex round 56, item 2: account A posts a pending reply under a liked parent, then switches
    /// to account B while a newer comment pushes that parent outside the loaded window; nothing of
    /// A (neither the pending reply nor A's liked parent snapshot) appears for B.
    @Test func row_c56_2_switchingAccountWithPendingReplyUnderLikedParentShowsNothingOfA() async {
        let client = Client()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let other = SiteComment(authorID: "o", handle: "otto", body: "top", created: base)
        let parentLikedByA = SiteComment(
            authorID: "a", handle: "ana", body: "liked parent", created: base.addingTimeInterval(1),
            likeCount: 1, isLiked: true, replyCount: 1
        )
        var parentForB = parentLikedByA
        parentForB.isLiked = false
        let newerRoot = SiteComment(authorID: "n", handle: "nora", body: "newer root", created: base.addingTimeInterval(2))

        client.pages = [
            nil: SiteCommentsPage(comments: [other, parentLikedByA], next: "p2"),
            "p2": SiteCommentsPage(comments: [sam], next: nil),
        ]
        client.repliesByParent = [parentLikedByA.id: [nil: SiteCommentsPage(comments: [leo], next: nil)]]

        var currentID: String? = "acct-a"
        let model = model(client, account: .signedIn(handle: "alice", hasConversations: true))
        model.ownAccountID = { currentID }
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parentLikedByA.id)
        await until { model.threads[1].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[1].root.isLiked, "account A liked the parent")

        // Hold A's reply Post so it remains pending with a cached liked parent snapshot.
        let postStarted = ReadGate(), postHold = ReadGate()
        client.postStarted = postStarted
        client.postHold = postHold
        let pendingReplyID = UUID()
        client.enqueueID(pendingReplyID)
        model.reply(to: model.threads[1].root)
        model.draft = "reply from A"
        model.post()
        await postStarted.wait()
        #expect(model.threads[1].replies.last?.id == pendingReplyID)
        #expect(model.threads[1].replies.last?.isPending == true)

        // Switch to B while a newer top-level comment pushes `parent` onto page 2, holding B's
        // replacement read to inspect the intermediate state (Codex round 57, item 1).
        client.pages = [
            nil: SiteCommentsPage(comments: [newerRoot, other], next: "p2"),
            "p2": SiteCommentsPage(comments: [parentForB, sam], next: nil),
        ]
        let bReadStarted = ReadGate(), bReadHold = ReadGate()
        client.holdNextRead(cursor: nil, started: bReadStarted, hold: bReadHold, snapshotBeforeHold: false)
        currentID = "acct-b"
        model.accountChanged(.signedIn(handle: "bob", hasConversations: true))
        #expect(model.threads[1].replies.map(\.id) == [leo.id], "A's pending reply is removed synchronously on switch")
        #expect(model.threads[1].root.replyCount == 1)
        #expect(model.threads.allSatisfy { !$0.root.isLiked && $0.replies.allSatisfy { !$0.isLiked } }, "no filled heart from A while B's read is held")
        await bReadStarted.wait()
        #expect(model.threads[1].replies.map(\.id) == [leo.id], "A's pending reply stays gone while B's read is held")
        await bReadHold.open()
        await until { model.windowReadsForTesting >= 1 }
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id], "A's parent snapshot and pending reply do not show for B")
        #expect(model.threads.allSatisfy { !$0.root.isLiked && $0.replies.allSatisfy { !$0.isLiked } }, "no filled heart from A")

        // Release A's held Post (refused for the switched account): still nothing of A appears.
        client.postFailure = .changed(.signedOut)
        client.postStarted = nil
        client.postHold = nil
        await postHold.open()
        await until { !model.isPosting && model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id])
        #expect(model.threads.allSatisfy { !$0.root.isLiked && $0.replies.allSatisfy { !$0.isLiked } })

        // Paging to page 2 as B loads B's truth for `parent` without A's heart or pending reply.
        model.loadMore()
        await until { !model.hasMore && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id, parentForB.id, sam.id])
        #expect(!model.threads[2].root.isLiked, "B sees the parent unliked")
        #expect(!model.threads[2].replies.contains { $0.id == pendingReplyID })
    }

    /// Codex round 57, item 1: switching accounts synchronously removes A's pending posts and
    /// parent snapshot rows from `threads` before B's replacement read answers, so B never sees
    /// A's unconfirmed text even while B's read is held or failing.
    @Test func row_c57_1_accountSwitchSynchronouslyRemovesPendingPostsAndSnapshotParents() async {
        // Variant 1: A's pending reply sits under a parent snapshot row not supplied by page 1.
        do {
            let client = Client()
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let other = SiteComment(authorID: "o", handle: "otto", body: "top", created: base)
            let parentLikedByA = SiteComment(
                authorID: "a", handle: "ana", body: "liked parent", created: base.addingTimeInterval(1),
                likeCount: 1, isLiked: true, replyCount: 1
            )
            var parentForB = parentLikedByA
            parentForB.isLiked = false
            let newerRoot = SiteComment(authorID: "n", handle: "nora", body: "newer root", created: base.addingTimeInterval(2))

            client.pages = [
                nil: SiteCommentsPage(comments: [other, parentLikedByA], next: "p2"),
                "p2": SiteCommentsPage(comments: [sam], next: nil),
            ]
            client.repliesByParent = [parentLikedByA.id: [nil: SiteCommentsPage(comments: [leo], next: nil)]]

            var currentID: String? = "acct-a"
            let model = model(client, account: .signedIn(handle: "alice", hasConversations: true))
            model.ownAccountID = { currentID }
            model.restoreRetry = .zero
            defer { model.close() }
            await model.load()
            model.toggleReplies(of: parentLikedByA.id)
            await until { model.threads[1].didLoadReplies && model.isIdleForTesting }

            // Hold A's reply Post, then re-read after `parentLikedByA` moves to page 2 so `threads`
            // holds both the parent snapshot row and A's pending reply.
            let postStarted = ReadGate(), postHold = ReadGate()
            client.postStarted = postStarted
            client.postHold = postHold
            let pendingReplyID = UUID()
            client.enqueueID(pendingReplyID)
            model.reply(to: model.threads[1].root)
            model.draft = "A's unconfirmed reply"
            model.post()
            await postStarted.wait()

            client.pages = [
                nil: SiteCommentsPage(comments: [newerRoot, other], next: "p2"),
                "p2": SiteCommentsPage(comments: [parentLikedByA, sam], next: nil),
            ]
            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 1 }
            #expect(model.threads.map(\.id) == [newerRoot.id, other.id, parentLikedByA.id], "A has parent snapshot row")
            #expect(model.threads[2].replies.map(\.id) == [pendingReplyID], "A has pending reply under snapshot")
            #expect(model.threads[2].replies[0].isPending)

            // Switch to B with B's replacement read held: snapshot parent and pending reply leave synchronously.
            client.pages = [
                nil: SiteCommentsPage(comments: [newerRoot, other], next: "p2"),
                "p2": SiteCommentsPage(comments: [parentForB, sam], next: nil),
            ]
            let bReadStarted = ReadGate(), bReadHold = ReadGate()
            client.holdNextRead(cursor: nil, started: bReadStarted, hold: bReadHold, snapshotBeforeHold: false)
            currentID = "acct-b"
            model.accountChanged(.signedIn(handle: "bob", hasConversations: true))
            #expect(model.threads.map(\.id) == [newerRoot.id, other.id], "snapshot parent leaves synchronously on switch")
            #expect(!model.threads.flatMap { [$0.root] + $0.replies }.contains { $0.id == pendingReplyID || $0.body == "A's unconfirmed reply" })
            #expect(model.threads.allSatisfy { !$0.root.isLiked && $0.replies.allSatisfy { !$0.isLiked } })

            await bReadStarted.wait()
            #expect(model.threads.map(\.id) == [newerRoot.id, other.id], "stays clean while B's read is held")

            // Even if B's replacement read keeps failing, A's rows never reappear.
            client.readError = .failed(.offline)
            let bRetryStarted = ReadGate(), bRetryHold = ReadGate()
            client.holdNextRead(cursor: nil, started: bRetryStarted, hold: bRetryHold, snapshotBeforeHold: false)
            await bReadHold.open()
            await bRetryStarted.wait()
            #expect(model.threads.map(\.id) == [newerRoot.id, other.id], "stays clean while B's read fails")
            #expect(!model.threads.flatMap { [$0.root] + $0.replies }.contains { $0.id == pendingReplyID })

            client.readError = nil
            await bRetryHold.open()
            await until { model.windowReadsForTesting >= 2 }

            client.postFailure = .changed(.signedOut)
            client.postStarted = nil
            client.postHold = nil
            await postHold.open()
            await until { !model.isPosting && model.windowReadsForTesting >= 3 && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [newerRoot.id, other.id])
        }

        // Variant 2: A's pending top-level post leaves synchronously when switching to B with B's read held.
        do {
            let client = Client()
            let likedByA = SiteComment(authorID: "a", handle: "ana", body: "liked", created: Date(), likeCount: 1, isLiked: true)
            var unlikedForB = likedByA
            unlikedForB.isLiked = false
            client.pages = [nil: SiteCommentsPage(comments: [likedByA, sam])]

            var currentID: String? = "acct-a"
            let model = model(client, account: .signedIn(handle: "alice", hasConversations: true))
            model.ownAccountID = { currentID }
            defer { model.close() }
            await model.load()

            let postStarted = ReadGate(), postHold = ReadGate()
            client.postStarted = postStarted
            client.postHold = postHold
            let pendingTopID = UUID()
            client.enqueueID(pendingTopID)
            model.draft = "A's unconfirmed top-level"
            model.post()
            await postStarted.wait()
            #expect(model.threads.map(\.id) == [pendingTopID, likedByA.id, sam.id])

            client.pages = [nil: SiteCommentsPage(comments: [unlikedForB, sam])]
            let bReadStarted = ReadGate(), bReadHold = ReadGate()
            client.holdNextRead(cursor: nil, started: bReadStarted, hold: bReadHold, snapshotBeforeHold: false)
            currentID = "acct-b"
            model.accountChanged(.signedIn(handle: "bob", hasConversations: true))
            #expect(model.threads.map(\.id) == [likedByA.id, sam.id], "A's pending top-level post leaves synchronously")
            #expect(!model.threads[0].root.isLiked, "A's heart clears synchronously")
            await bReadStarted.wait()
            #expect(model.threads.map(\.id) == [likedByA.id, sam.id])

            await bReadHold.open()
            client.postFailure = .changed(.signedOut)
            client.postStarted = nil
            client.postHold = nil
            await postHold.open()
            await until { !model.isPosting && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [likedByA.id, sam.id])
        }
    }

    /// Codex round 57, item 3: when replies repeatedly answer `.changed(.off)` while the top-level
    /// read succeeds, the window loop routes the contradiction through exponential backoff instead
    /// of spinning through `readOffState()`, and keeps the displayed rows until a definitive answer arrives.
    @Test func row_c57_3_contradictoryReplyOffFollowsBackoffAndKeepsRows() async {
        let client = Client()
        let parent = SiteComment(authorID: "a", handle: "ana", body: "root", created: Date(), replyCount: 1)
        client.pages = [nil: SiteCommentsPage(comments: [parent, sam])]
        client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [leo])]]

        let sleeper = RetrySleeper()
        let model = model(client)
        model.sleepForRetry = { duration in await sleeper.park(duration) }
        defer { model.close() }
        await model.load()
        model.toggleReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        let first = FixedChoices.commentRestoreRetryFirst
        let second = min(first * 2, FixedChoices.commentRestoreRetryCap)
        let third = min(second * 2, FixedChoices.commentRestoreRetryCap)

        // Replies repeatedly answer `.changed(.off)` while top-level reads continue to succeed.
        client.replyError = .changed(.off)
        let topBefore = client.reads.count
        let repliesBefore = client.replyReads.count
        model.nameRemoved(from: sam.id, account: "me")

        await sleeper.waitUntilSleeping(step: 1)
        let waits1 = await sleeper.durations
        #expect(waits1 == [first], "first contradictory .off waits initial backoff")
        #expect(client.reads.count == topBefore + 1, "one top-level read per backoff attempt")
        #expect(client.replyReads.count == repliesBefore + 1, "one reply read per backoff attempt")
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [parent.id, sam.id], "displayed rows stay during backoff")
        #expect(model.threads[0].replies.map(\.id) == [leo.id])
        #expect(!model.isIdleForTesting)

        await sleeper.resumeOne()
        await sleeper.waitUntilSleeping(step: 2)
        let waits2 = await sleeper.durations
        #expect(waits2 == [first, second], "second contradictory .off doubles backoff")
        #expect(client.reads.count == topBefore + 2)
        #expect(client.replyReads.count == repliesBefore + 2)
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        await sleeper.resumeOne()
        await sleeper.waitUntilSleeping(step: 3)
        let waits3 = await sleeper.durations
        #expect(waits3 == [first, second, third], "third contradictory .off continues exponential backoff")
        #expect(client.reads.count == topBefore + 3)
        #expect(client.replyReads.count == repliesBefore + 3)
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        // Once replies succeed again, the window read finishes cleanly and resets backoff.
        client.replyError = nil
        await sleeper.resumeOne()
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        // An `.off` action while replies still contradict top-level also backs off from `first`,
        // then settles once a definitive top-level `.off` answer arrives.
        client.likeFailure = .changed(.off)
        client.replyError = .changed(.off)
        model.toggleLike(sam)
        await sleeper.waitUntilSleeping(step: 4)
        let waits4 = await sleeper.durations
        #expect(waits4 == [first, second, third, first], "backoff resets after success and covers .off actions")
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [parent.id, sam.id])

        client.readError = .off(.optedOut)
        await sleeper.resumeOne()
        await until { model.phase == .off(.optedOut) && model.isIdleForTesting }
        #expect(model.phase == .off(.optedOut))
        #expect(model.threads.isEmpty)
    }

    /// Codex round 58, item 1: collapsing a loaded thread with a pending reply, finishing a window
    /// re-read, and re-expanding restores the pending reply's contribution to `root.replyCount` so
    /// a refusal returns to the server count without hiding the replies button, while reattaching
    /// a confirmed own reply does not increment the server count.
    @Test func row_c58_1_reexpandingAfterRereadWithPendingReplyRestoresReplyCount() async {
        // Pending reply: re-expanding restores +1 so a refusal leaves the server count and replies button intact.
        do {
            let client = Client()
            let parent = SiteComment(authorID: "a", handle: "ana", body: "root", created: Date(), replyCount: 1)
            client.pages = [nil: SiteCommentsPage(comments: [parent, sam])]
            client.repliesByParent = [parent.id: [nil: SiteCommentsPage(comments: [leo])]]

            let model = model(client)
            defer { model.close() }
            await model.load()
            model.toggleReplies(of: parent.id)
            await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].root.replyCount == 1)
            #expect(model.threads[0].replies.map(\.id) == [leo.id])

            let postStarted = ReadGate(), postHold = ReadGate()
            client.postStarted = postStarted
            client.postHold = postHold
            let pendingID = UUID()
            client.enqueueID(pendingID)
            model.reply(to: model.threads[0].root)
            model.draft = "pending reply"
            model.post()
            await postStarted.wait()
            #expect(model.isPosting)
            #expect(model.threads[0].root.replyCount == 2)
            #expect(model.threads[0].replies.map(\.id) == [leo.id, pendingID])
            #expect(model.threads[0].replies.last?.isPending == true)

            // Collapse while pending, then finish a window re-read returning the server's count.
            model.toggleReplies(of: parent.id)
            #expect(!model.threads[0].isExpanded)
            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 1 }
            #expect(!model.threads[0].isExpanded)
            #expect(model.threads[0].didLoadReplies)
            #expect(model.threads[0].root.replyCount == 1)
            #expect(model.threads[0].replies.map(\.id) == [leo.id])

            // Re-expanding reattaches the pending reply and restores its contribution to `replyCount`.
            model.toggleReplies(of: parent.id)
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].replies.map(\.id) == [leo.id, pendingID])
            #expect(model.threads[0].replies.last?.isPending == true)
            #expect(model.threads[0].root.replyCount == 2, "pending reply count is restored on re-expand")

            // Collapsing and re-expanding without another re-read does not double-count.
            model.toggleReplies(of: parent.id)
            model.toggleReplies(of: parent.id)
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].root.replyCount == 2)

            // Refuse the pending post while holding its follow-up window re-read so `remove(_:)` is checked directly.
            client.postFailure = .offline
            client.postStarted = nil
            client.postHold = nil
            let refusalReadStarted = ReadGate(), refusalReadHold = ReadGate()
            client.holdNextRead(cursor: nil, started: refusalReadStarted, hold: refusalReadHold, snapshotBeforeHold: false)
            await postHold.open()
            await refusalReadStarted.wait()
            await until { !model.isPosting }
            #expect(model.postFailure == .offline)
            #expect(model.threads[0].replies.map(\.id) == [leo.id])
            #expect(model.threads[0].root.replyCount == 1, "replyCount equals server count so replies button stays")
            #expect(model.threads[0].isExpanded, "thread stays expanded for its existing reply")

            await refusalReadHold.open()
            await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
            #expect(model.threads[0].root.replyCount == 1)
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].replies.map(\.id) == [leo.id])
        }

        // Confirmed reply: re-expanding after a window re-read does not overcount the server total.
        do {
            let client = Client()
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let parent = SiteComment(authorID: "a", handle: "ana", body: "long root", created: base, replyCount: 25)
            let replies = (1...25).map { i in
                SiteComment(authorID: "u\(i)", handle: "u\(i)", body: "reply \(i)", created: base.addingTimeInterval(TimeInterval(i)))
            }
            client.pages = [nil: SiteCommentsPage(comments: [parent])]
            client.repliesByParent = [
                parent.id: [
                    nil: SiteCommentsPage(comments: Array(replies[0..<20]), next: "20"),
                    "20": SiteCommentsPage(comments: Array(replies[20..<25]), next: nil),
                ],
            ]

            let model = model(client)
            defer { model.close() }
            await model.load()
            model.toggleReplies(of: parent.id)
            await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
            #expect(model.threads[0].root.replyCount == 25)

            let confirmedID = UUID()
            client.enqueueID(confirmedID)
            model.reply(to: model.threads[0].root)
            model.draft = "confirmed reply"
            model.post()
            await until { !model.isPosting && model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.threads[0].root.replyCount == 26)
            #expect(model.threads[0].replies.last?.id == confirmedID)
            #expect(model.threads[0].replies.last?.isPending == false)

            model.toggleReplies(of: parent.id)
            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
            #expect(model.threads[0].root.replyCount == 26)
            #expect(model.threads[0].replies.count == 20)

            model.toggleReplies(of: parent.id)
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].replies.last?.id == confirmedID)
            #expect(model.threads[0].replies.last?.isPending == false)
            #expect(model.threads[0].root.replyCount == 26, "confirmed own reply does not add to the server count")
        }
    }

    @Test func windowScrollAnchorPreservesVisibleRowAcrossWindowReplacement() async {
        func thread(_ comment: SiteComment) -> SiteCommentThread { SiteCommentThread(root: comment) }
        let a = SiteComment(authorID: "a", handle: "ana", body: "a", created: Date())
        let b = SiteComment(authorID: "b", handle: "bob", body: "b", created: Date())
        let c = SiteComment(authorID: "c", handle: "cat", body: "c", created: Date())
        let d = SiteComment(authorID: "d", handle: "dan", body: "d", created: Date())
        let x = SiteComment(authorID: "x", handle: "xen", body: "x", created: Date())

        let previous = [a.id, b.id, c.id, d.id]
        let visible: Set<UUID> = [c.id, d.id]

        // Unchanged prefix above the leading visible thread: no scroll jump.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(b), thread(c), thread(d), thread(x)], visible: visible
        ) == nil)

        // Insertion above the leading visible thread: anchor on `c`.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(x), thread(a), thread(b), thread(c), thread(d)], visible: visible
        ) == c.id)

        // Same-length replacement above the leading visible thread: still anchor on `c`.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(x), thread(c), thread(d)], visible: visible
        ) == c.id)

        // Leading visible thread removed: fall back to the next surviving visible thread `d`.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(b), thread(d)], visible: visible
        ) == d.id)

        // No surviving visible threads or empty visible set: no anchor.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(b)], visible: visible
        ) == nil)
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(x), thread(a), thread(b), thread(c), thread(d)], visible: []
        ) == nil)

        // Integration: a live window re-read records `previousWindowThreadIDs` right before bumping `windowVersion`.
        let client = Client()
        client.pages = [nil: SiteCommentsPage(comments: [a, b, c, d])]
        let model = model(client)
        defer { model.close() }
        await model.load()
        let beforeVersion = model.windowVersion

        client.pages = [nil: SiteCommentsPage(comments: [x, a, b, c, d])]
        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowVersion > beforeVersion && model.isIdleForTesting }
        #expect(model.previousWindowThreadIDs == [a.id, b.id, c.id, d.id])
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: model.previousWindowThreadIDs, current: model.threads, visible: visible
        ) == c.id)
    }
}
#endif
