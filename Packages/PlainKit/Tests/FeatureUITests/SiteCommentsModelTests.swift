#if os(iOS)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
import Messages
import MessagesCore
import Testing

@MainActor @Suite struct SiteCommentsModelTests {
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

    /// One step at a time, without fixed sleeps.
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
        /// In milliseconds.
        var likeDelay = 0
        var oneError: SiteCommentsReadError?
        private var _oneReads = 0
        var oneReads: Int { lock.withLock { _oneReads } }
        /// With its parent, for a reply.
        var oneFound: (comment: SiteComment, parent: SiteComment?)?
        private var _stored: [UUID: (comment: SiteComment, parent: SiteComment?)] = [:]
        var stored: [UUID: (comment: SiteComment, parent: SiteComment?)] {
            get { lock.withLock { _stored } }
            set { lock.withLock { _stored = newValue } }
        }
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
            // As production's `/one` (`server/internal/comments/read.go`): nil for a non-visible
            // root, deleted roots with replies included.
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

    /// Another account never sees the words in the field.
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

    /// Signing in to post them, a session that ended and came back, setting up, a ban, or another
    /// letter case of the handle.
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

    /// B may have signed in and out meanwhile, unseen while the sheet was closed.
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

    /// One sheet open while A signs in, then closed: the other host's words go with whoever signs
    /// in.
    @Test func signingInWithOneSheetOpenKeepsTheOtherHostsSignedOutDraft() {
        var kept = SiteCommentKeptDrafts()
        let ana = SiteCommentsAccount.signedIn(handle: "ana", hasConversations: false)
        let nobody = SiteCommentDraftOwner(.signedOut)
        kept.keep("first", for: "a.com", owner: nobody)
        kept.keep("second", for: "b.com", owner: nobody)
        kept.keep("first, signed in", for: "a.com", owner: SiteCommentDraftOwner(ana))
        #expect(kept.draft(for: "b.com", as: ana).text == "second")
    }

    /// The kept draft is A's, so B never gets it.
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

    /// Whatever the account at open.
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

    /// The automatic run of empty pages ends with a cursor left: the empty list offers the next
    /// page, not "No comments yet".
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

    /// The empty list says so, with Try Again, and Try Again reads the page.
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

    /// The list brings it to the top, its row is the one VoiceOver lands on, and its ground is
    /// tinted.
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

    /// The parent goes to the top, the list then shows all of the reply, and the reply is the
    /// comment marked.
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

    /// The parent, not on the first page, shows as "Deleted comment", never its words, and a
    /// refusal later puts it back.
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

    final class Deleting {
        var ids: Set<UUID>
        init(_ ids: Set<UUID>) { self.ids = ids }
    }

    /// The sheet says it is gone. The parent's Delete goes through and the reply's is refused: the
    /// reply comes back read again, under "Deleted comment", never the parent's old words, and the
    /// line goes.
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

    /// A reply posted while the refused comment was hidden stays, and its post still lands.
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

    /// The sheet asks again until a read answers, then puts the comment under its parent, whose
    /// other replies are one tap above it.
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

    /// The sheet shows the off state alone.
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

    /// The server's count had it all along.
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

    /// No sign-in offer, no writing, one line.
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

    /// A root, a root with replies, or a reply; a later refusal puts it back with its reply count
    /// intact.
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

        second.deletingChanged([lone.id])
        #expect(second.threads.map(\.id) == [rootWithReply.id])
        #expect(second.deleteRefused(lone.id))
        await until { second.threads.map(\.id) == [rootWithReply.id, lone.id] }
        #expect(second.threads.map(\.id) == [rootWithReply.id, lone.id])
        #expect(second.toast == "Couldn't delete")

        second.deletingChanged([ownReply.id])
        #expect(second.threads[0].replies.isEmpty)
        #expect(second.threads[0].root.replyCount == 0)
        #expect(second.deleteRefused(ownReply.id))
        await until { second.threads[0].replies.map(\.id) == [ownReply.id] }
        #expect(second.threads[0].replies.map(\.id) == [ownReply.id])
        #expect(second.threads[0].root.replyCount == 1)

        second.deletingChanged([rootWithReply.id])
        #expect(second.threads[0].root.state == .deleted)
        #expect(second.threads[0].root.body.isEmpty)
        #expect(second.deleteRefused(rootWithReply.id))
        await until { second.threads[0].root.state == .visible }
        #expect(second.threads[0].root.state == .visible)
        #expect(second.threads[0].root.body == "parent")
    }

    /// The read began before the delete, and answers once Messages has cleared `commentsDeleting`;
    /// a read started after the deletion shows a reused id.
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

        let started = ReadGate(), hold = ReadGate()
        client.readStarted = started
        client.readHold = hold
        let refresh = Task { await second.load() }
        await started.wait()

        first.delete(own)
        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        second.deletingChanged([own.id])
        second.deletingChanged([])
        client.readStarted = nil
        client.readHold = nil
        second.deleteConfirmed(own.id)

        await hold.open()
        await refresh.value
        await until { second.isIdleForTesting }
        #expect(second.threads.map(\.id) == [ana.id], "stale read does not bring the deleted comment back")

        let reused = SiteComment(id: own.id, authorID: "me", handle: "me", isOwn: true, body: "reused", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [reused, ana])]
        await second.load()
        #expect(second.threads.map(\.id) == [own.id, ana.id], "later read shows a reused id")
        #expect(second.threads.first?.root.body == "reused")
    }

    /// Nothing is marked and `openedAt` stays unset; the replies stay.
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

    /// Messages confirms the deletion before the held first read returns.
    @Test func row_c48_2_aSheetOpenedDuringADeleteNeverBringsItBack() async {
        let client = Client()
        let own = SiteComment(authorID: "me", handle: "me", isOwn: true, body: "mine", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [own, ana])]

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

        client.pages = [nil: SiteCommentsPage(comments: [ana])]
        deleting = []
        model.deletingChanged([])
        client.readStarted = nil
        client.readHold = nil
        model.deleteConfirmed(own.id)

        await hold.open()
        await firstLoad.value
        await until { model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [ana.id], "confirmed deletion keeps the stale first read from showing the deleted comment")
    }

    /// The Delete is still pending: the placeholder and the gone notice show; a refusal clears the
    /// notice and brings the comment back.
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

    /// The first read is held, and the refusal arrives before or after `commentsDeleting` empties.
    @Test func row_c49_1_aRefusalBeforeTheSetEmptiesKeepsTheComment() async {
        // The refusal arrives before the pending set empties.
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

        // The pending set empties before the refusal arrives.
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

        // The read returns before `isDeleting` clears.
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

    /// The second sheet never saw the id in `commentsDeleting`: `deleteConfirmed` drops its row and
    /// keeps it out of an earlier held read, while a later read shows a reused id. A comment with
    /// replies stays as a placeholder.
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

        // Neither id was ever pending here: only the confirmed-delete events come.
        client.pages = [nil: SiteCommentsPage(comments: [deletedParent, ana])]
        client.readStarted = nil
        client.readHold = nil
        second.deletingChanged([])
        second.deleteConfirmed(own.id)
        second.deleteConfirmed(parentWithReply.id)
        #expect(second.threads.map(\.id) == [parentWithReply.id, ana.id], "lone row leaves immediately")
        #expect(second.threads[0].root.state == .deleted && second.threads[0].root.body.isEmpty, "parent with replies becomes deleted placeholder")

        await hold.open()
        await refresh.value
        await until { second.isIdleForTesting }
        #expect(second.threads.map(\.id) == [parentWithReply.id, ana.id], "earlier read does not bring the confirmed delete back")
        #expect(second.threads[0].root.state == .deleted)

        let reused = SiteComment(id: own.id, authorID: "me", handle: "me", isOwn: true, body: "reused", created: Date())
        client.pages = [nil: SiteCommentsPage(comments: [reused, ana])]
        await second.load()
        #expect(second.threads.map(\.id) == [own.id, ana.id], "later read shows a comment reusing the id")
        #expect(second.threads.first?.root.body == "reused")
    }

    /// Production's `/one` returns nil for non-visible roots, so the placeholder must not depend on
    /// it; it goes once its replies are gone.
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

        client.pages = [nil: SiteCommentsPage(comments: [sam])]
        client.stored[leo.id] = nil
        client.repliesGone = [parent.id]
        model.deleteConfirmed(leo.id)
        await until { model.threads.map(\.id) == [sam.id] && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [sam.id])
    }

    /// The block took the author's rows out of memory: every loaded page and expanded reply list is
    /// read again.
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

        model.block(robinRoot1)
        await until {
            model.windowReadsForTesting >= 1 && model.isIdleForTesting
                && model.threads.map(\.id) == [rootWithReplies.id, sam.id]
                && model.threads[0].replies.map(\.id) == [leo.id]
        }
        #expect(model.threads.map(\.id) == [rootWithReplies.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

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

    /// The answer is lost after the server stored the post: it reconciles with the recovery read
    /// and never inserts a second row on an unchanged retry.
    @Test func row_c51_3_lostPostResponseRecoveredByRereadNeverDuplicatesOnRetry() async {
        // The recovery read ends before Try Again: the failed state and the draft clear.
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

        // Try Again unchanged while the recovery read is still held.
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

            client.postFailure = nil
            let retryStarted = ReadGate(), retryHold = ReadGate()
            client.postStarted = retryStarted
            client.postHold = retryHold
            model.post()
            await retryStarted.wait()
            #expect(model.threads.map(\.id) == [postID, ana.id], "single pending row")

            // The recovery read ends before the retry's answer arrives.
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

    /// The refusal comes both as `.notDeleted` and as `commentDeleteRefused`, in both orders, with
    /// the first window read held.
    @Test func row_c51_4_refusedDeleteRestoresInBothDeliveryOrdersWithHeldReread() async {
        // `.notDeleted` first; `deleteRefused` then marks the held window dirty for one follow-up
        // read.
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

            #expect(!model.deleteRefused(own.id), "direct answer already handled this attempt")
            await read1Hold.open()
            await until { model.threads.map(\.id) == [own.id, ana.id] && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [own.id, ana.id], "coalesced window re-read restores the comment")
            #expect(model.threads[0].root.body == "keep me")
        }

        // `deleteRefused` first, then `.notDeleted`.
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

    /// The reply's parent is outside the first page, and its name removal ends before the older
    /// read of the reply returns.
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

        // The window read has the fresh parent and reply while the first `/one(reply)` is still
        // held.
        client.stored[parentWithMention.id] = (parentWithoutMention, nil)
        client.stored[sharedReply.id] = (sharedReply, parentWithoutMention)
        model.nameRemoved(from: parentWithMention.id, account: "me")
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }

        await replyHold.open()
        await loadTask.value
        await until { model.isIdleForTesting }
        #expect(model.threads.first?.id == parentWithMention.id)
        #expect(model.threads.first?.root.mentions.isEmpty == true, "parent shows current content without the removed name")
        #expect(model.threads.first?.replies.map(\.id) == [sharedReply.id])
        #expect(model.openedAt == sharedReply.id)
    }

    /// The window read applies the server's truth without a spurious Unlike, and the sheet settles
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

        // The window read carries `isLiked: false`, the truth before the Like settles.
        model.removeMyName(from: model.threads[0].root)
        await until { model.windowReadsForTesting >= 1 && model.threads[0].root.mentions.isEmpty }
        #expect(model.threads[0].root.mentions.isEmpty, "window re-read applied the name removal")

        client.likeStarted = nil
        client.likeHold = nil
        await likeHold.open()
        await until { model.threads[0].root.isLiked && model.isIdleForTesting }
        #expect(client.likes == [true], "only one Like request left")
        #expect(model.threads[0].root.isLiked)
        #expect(model.threads[0].root.likeCount == 1)
        #expect(model.threads[0].root.mentions.isEmpty)
    }

    /// The refusal's window read is tried again while offline, not dropped, and restores the
    /// comment on reconnect.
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

        client.readError = .failed(.offline)
        model.delete(own)
        await until { model.toast != nil && client.reads.count >= 3 }
        #expect(!model.deleteRefused(own.id), "duplicate refusal event does not repeat toast")
        #expect(model.threads.map(\.id) == [ana.id], "still waiting to reconnect")

        client.readError = nil
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [own.id, ana.id], "reconnecting restores the refused comment")
        #expect(model.threads[0].root.body == "offline mine")
    }

    /// The root is deleted in another sheet while this one's first page is in flight: the
    /// placeholder and its surviving replies stay.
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

        client.pages = [nil: SiteCommentsPage(comments: [deletedParent, sam])]
        model.deleteConfirmed(parent.id)
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].root.state == .deleted)

        // Its generation is superseded.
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

    /// The first 20 of 21 replies are by blocked authors, so the first reply page is empty with a
    /// cursor: the placeholder stays and the cursor leads to the visible reply.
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

        model.toggleReplies(of: parent.id)
        await until { model.threads[0].replies.map(\.id) == [visibleReply.id] && model.isIdleForTesting }
        #expect(model.threads[0].replies.map(\.id) == [visibleReply.id])
        #expect(!model.threads[0].hasMoreReplies)

        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.threads[0].root.state == .deleted)
        #expect(model.threads[0].replies.map(\.id) == [visibleReply.id])
    }

    /// The page is the last one, empty after filtering: the window extends to read it again, for
    /// comments and for replies.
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

            // Before page 2 reaches the model; the unblock's window read is held.
            client.pages["p2"] = SiteCommentsPage(comments: [robinRoot], next: nil)
            let unblockStarted = ReadGate(), unblockHold = ReadGate()
            client.holdNextRead(cursor: nil, started: unblockStarted, hold: unblockHold, snapshotBeforeHold: false)
            model.friendsChanged(blocksChanged: ["r"])
            await unblockStarted.wait()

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

            // Before reply page 2 reaches the model; the unblock's window read is held.
            client.repliesByParent[parent.id]?["r2"] = SiteCommentsPage(comments: [robinReply], next: nil)
            let unblockStarted = ReadGate(), unblockHold = ReadGate()
            client.holdNextRead(cursor: nil, started: unblockStarted, hold: unblockHold, snapshotBeforeHold: false)
            model.friendsChanged(blocksChanged: ["r"])
            await unblockStarted.wait()

            await r2Hold.open()
            await unblockHold.open()
            await until { model.threads[0].replies.map(\.id) == [leo.id, robinReply.id] && model.isIdleForTesting }
            #expect(model.threads[0].replies.map(\.id) == [leo.id, robinReply.id], "unblocked reply on page 2 appears")
            #expect(!model.threads[0].hasMoreReplies)
        }
    }

    /// The recovery read of a lost-answer Post holds a stale mention: it is dropped, and the row
    /// settles to plain `@handle`.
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

        // It holds the row from before the block, with Sam's mention.
        let recoveryStarted = ReadGate(), recoveryHold = ReadGate()
        client.holdNextRead(cursor: nil, started: recoveryStarted, hold: recoveryHold, snapshotBeforeHold: true)

        model.draft = "@sam hi"
        model.post()
        await recoveryStarted.wait()
        await until { model.postFailure == .offline }
        #expect(model.threads.map(\.id) == [ana.id], "failed post is absent from the sheet while recovery is held")

        samBlocked = true
        var withoutMention = client.pages[nil]!.comments.first { $0.id == postID }!
        #expect(withoutMention.mentions == [samMention], "recovery read snapshotted the mention before the block")
        withoutMention.mentions = []
        client.pages = [nil: SiteCommentsPage(comments: [withoutMention, ana], mentionsOn: true)]
        model.friendsChanged(blocksChanged: ["s"])

        await recoveryHold.open()
        await until { model.threads.map(\.id) == [postID, ana.id] && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [postID, ana.id])
        #expect(model.threads[0].root.body == "@sam hi")
        #expect(model.threads[0].root.mentions.isEmpty, "stale recovery read never restores blocked friend's mention")
        #expect(model.postFailure == nil)
        #expect(model.draft.isEmpty)
    }

    /// The reply lookup is held meanwhile: both names go, and the reply is placed under its parent.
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

        client.stored[parentWithMention.id] = (parentWithoutMention, nil)
        client.stored[replyWithMention.id] = (replyWithMention, parentWithoutMention)
        let firstWindowStarted = ReadGate(), firstWindowHold = ReadGate()
        client.holdNextRead(cursor: nil, started: firstWindowStarted, hold: firstWindowHold, snapshotBeforeHold: true)
        model.nameRemoved(from: parentWithMention.id, account: "me")
        await firstWindowStarted.wait()

        client.stored[replyWithMention.id] = (replyWithoutMention, parentWithoutMention)
        model.nameRemoved(from: replyWithMention.id, account: "me")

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

    /// The read is account A's: dropped after a switch to B or a sign-out, it shows nothing of A's
    /// ownership, likes or visibility.
    @Test func row_c53_1_aHeldReadFromAccountALandsAfterSwitchToBAndShowsNothingOfA() async {
        // From A to B.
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

            let aStarted = ReadGate(), aHold = ReadGate()
            client.holdNextRead(cursor: nil, started: aStarted, hold: aHold, snapshotBeforeHold: true)
            model.nameRemoved(from: UUID(), account: "a")
            await aStarted.wait()

            // B does not own `aOwn`, has not liked `likedByA`, blocks `xavier`, owns `bOwn`.
            var aForB = aOwn; aForB.isOwn = false
            var samForB = likedByA; samForB.isLiked = false
            var bForB = bOwn; bForB.isOwn = true
            client.pages = [nil: SiteCommentsPage(comments: [aForB, samForB, bForB])]
            currentID = "b"
            model.accountChanged(.signedIn(handle: "bob", hasConversations: true))

            await aHold.open()
            await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
            #expect(model.threads.map(\.id) == [aOwn.id, likedByA.id, bOwn.id], "nothing only A sees stays")
            #expect(!model.threads[0].root.isOwn, "no ownership of A")
            #expect(!model.threads[1].root.isLiked, "no filled heart from A")
            #expect(model.threads[2].root.isOwn, "B owns B's comment")
        }

        // Signed out, with nobody blocked.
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

    /// A Delete of unknown outcome is dropped with the history: every open sheet stops hiding the
    /// comment and reads again.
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

        deleting.insert(own.id)
        first.delete(own)
        second.deletingChanged(deleting)
        await until { first.threads.map(\.id) == [ana.id] && second.threads.map(\.id) == [ana.id] && first.isIdleForTesting }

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

    /// Once a newer window read has succeeded.
    @Test func row_c53_4_heldOffPaginationAnswersAreIgnoredAfterNewerReread() async {
        // For comments.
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

            client.offCursor = nil
            model.nameRemoved(from: ana.id, account: "me")
            await until { model.windowReadsForTesting >= 1 }
            #expect(model.windowReadsForTesting >= 1, "newer window re-read completed before releasing stale page")
            #expect(model.phase == .thread)

            await p2Hold.open()
            await until { model.isIdleForTesting }
            #expect(model.isIdleForTesting)
            #expect(model.phase == .thread, "stale top-level off response never replaces the enabled thread")
            #expect(model.threads.map(\.id) == [ana.id])
        }

        // For replies.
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

            client.replyError = nil
            model.nameRemoved(from: parent.id, account: "me")
            await until { model.windowReadsForTesting >= 1 }
            #expect(model.windowReadsForTesting >= 1, "newer window re-read completed before releasing stale reply page")
            #expect(model.phase == .thread)

            await r2Hold.open()
            await until { model.isIdleForTesting }
            #expect(model.isIdleForTesting)
            #expect(model.phase == .thread, "stale reply off response never replaces the enabled thread")
            #expect(model.threads.map(\.id) == [parent.id])
            #expect(model.threads[0].replies.map(\.id) == [leo.id])
        }
    }

    /// Page 1 has rows, page 2 only blocked authors, page 3 is visible: reaching page 2 during a
    /// window refresh goes on to page 3 instead of stalling on the same last row.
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

            // Its page 1 is held while the reader reaches page 2.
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

    /// Recovery ends during the retry's daily-count lookup: it clears the retry, with no new id and
    /// no second Post.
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

        // The post is stored, its answer lost; the recovery read is held.
        let recoveryStarted = ReadGate(), recoveryHold = ReadGate()
        client.holdNextRead(cursor: nil, started: recoveryStarted, hold: recoveryHold, snapshotBeforeHold: false)
        model.post()
        await recoveryStarted.wait()
        await until { model.postFailure == .offline && !model.isPosting }
        #expect(client.posts.map(\.id) == [postID])

        client.postFailure = nil
        let countsStarted = ReadGate(), countsHold = ReadGate()
        model.mentionCounts = { _, _ in
            await countsStarted.open()
            await countsHold.wait()
            return [:]
        }
        model.post()
        await countsStarted.wait()

        await recoveryHold.open()
        await until {
            model.threads.first?.id == postID && model.threads.first?.root.isPending == false && model.postFailure == nil
        }

        await countsHold.open()
        await until { !model.isPosting && model.isIdleForTesting }
        #expect(client.posts.map(\.id) == [postID], "no second Post after recovery confirmed the retry id")
        #expect(model.threads.map(\.id) == [postID, ana.id])
        #expect(model.postFailure == nil)
        #expect(model.draft.isEmpty)
    }

    /// A `hasConversations` change is not a change of account: the rollback state stays, and a
    /// `.gone` answer still reads again and removes the comment.
    @Test func row_c54_2_hasConversationsChangeDuringLikeWhoseAnswerIsGoneRemovesComment() async {
        // A `.gone` answer.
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

            // The first conversation, while the Like is out.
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

        // An offline Like still rolls back the heart.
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

    /// A card at reply 45 of 50, the first 20 loaded, a window read, then More Replies twice.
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

        model.moreReplies(of: parent.id)
        await until { model.threads[0].didLoadReplies && model.isIdleForTesting }
        #expect(model.threads[0].didLoadReplies && model.isIdleForTesting)
        #expect(model.threads[0].hasMoreReplies)

        model.nameRemoved(from: parent.id, account: "me")
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 1 && model.isIdleForTesting, "window re-read completed before checking order (Codex round 55, item 5)")
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [target.id])

        // Reply 45 stays after 1 to 40, then settles into 1 to 50.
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

    /// Under a root with 40 replies, 20 of them loaded: the confirmed reply stays locally across
    /// reads without seeking, and the local copy goes once paging reaches it.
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

        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [postedID])

        model.moreReplies(of: parent.id)
        await until { model.threads[0].replies.count == 41 && model.isIdleForTesting }
        #expect(model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies.map(\.id) + [postedID])

        model.moreReplies(of: parent.id)
        await until { !model.threads[0].hasMoreReplies && model.isIdleForTesting }
        #expect(!model.threads[0].hasMoreReplies && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies.map(\.id) + [postedID])
    }

    /// Under 1,000 replies with one page loaded: no 50-page seek.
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

        model.friendsChanged(blocksChanged: ["other"])
        await until { model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.windowReadsForTesting >= 2 && model.isIdleForTesting)
        #expect(model.threads[0].replies.map(\.id) == replies[0..<20].map(\.id) + [postedID])
        #expect(model.threads[0].replies.last?.isPending == false)
    }

    /// Under two parents, with the first one's window read held.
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

        // So post B supersedes it.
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

    /// The parent moves beyond the loaded pages while the reply posts: both stay after the loaded
    /// rows, then move into the server's place once paging reaches it.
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

        // The Post is held so that a newer comment shifts `parent` onto page 2 before the read.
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

    /// The parent is on page 2, the reply on reply page 2: each is resolved by itself when paging
    /// reaches it, in either order.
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

        // The comments' page 2 first.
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

        // The replies' pages first.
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

    /// Whether or not its parent is on the first page, across the first load and later window
    /// reads, with `openedAt` set to it.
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

        // The parent is not on the first page.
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

    /// The first page does not hold the target. It and page 1 stay visible (never `.loading`)
    /// through every trigger the Passport's hand-over can cause: `nameRemoved`, `accountChanged`
    /// with the same identity, and a repeated `loadIfNeeded()`.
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

        await model.loadIfNeeded()
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

        // The rows stay while its window read is out and after it lands.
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

        // The same identity: only `hasConversations` flips.
        model.accountChanged(.signedIn(handle: "me", hasConversations: true))
        #expect(model.phase == .thread)
        #expect(model.openedAt == target.id)
        #expect(model.threads.map(\.id) == [target.id, ana.id, sam.id])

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

    /// The displayed rows, kept posts and card target stay, and the read is tried again with
    /// backoff until answered.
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

        client.readError = nil
        await until { model.windowReadsForTesting > windowReadsBefore && model.isIdleForTesting }
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [cardComment.id, parent.id, sam.id])
        #expect(model.threads[1].replies.last?.id == postedID)
        #expect(model.openedAt == cardComment.id)

        // A later `.off(.optedOut)` answer settles to off.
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

    /// Neither A's pending reply nor the parent as A liked it, though a newer comment pushed that
    /// parent outside the loaded pages.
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

        // The reply's Post is held, so it stays pending with its liked parent's snapshot.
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

        // B's own read is held, to see the state in between.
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

        client.postFailure = .changed(.signedOut)
        client.postStarted = nil
        client.postHold = nil
        await postHold.open()
        await until { !model.isPosting && model.windowReadsForTesting >= 2 && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id])
        #expect(model.threads.allSatisfy { !$0.root.isLiked && $0.replies.allSatisfy { !$0.isLiked } })

        // Without A's heart or pending reply.
        model.loadMore()
        await until { !model.hasMore && model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [newerRoot.id, other.id, parentForB.id, sam.id])
        #expect(!model.threads[2].root.isLiked, "B sees the parent unliked")
        #expect(!model.threads[2].replies.contains { $0.id == pendingReplyID })
    }

    /// At once, before B's read answers, and also while it fails.
    @Test func row_c57_1_accountSwitchSynchronouslyRemovesPendingPostsAndSnapshotParents() async {
        // A pending reply under a parent snapshot that page 1 does not supply.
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

            // The parent moves to page 2, so `threads` holds both its snapshot and A's pending
            // reply.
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

        // A pending top-level post.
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

    /// The replies answer `.changed(.off)` while the comments' read succeeds: the window loop backs
    /// off instead of spinning through `readOffState()`, and keeps the rows until a definitive
    /// answer.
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

        // The backoff is reset.
        client.replyError = nil
        await sleeper.resumeOne()
        await until { model.windowReadsForTesting >= 1 && model.isIdleForTesting }
        #expect(model.phase == .thread)
        #expect(model.threads.map(\.id) == [parent.id, sam.id])
        #expect(model.threads[0].replies.map(\.id) == [leo.id])

        // An `.off` action meanwhile also backs off from `first`, and settles with a definitive
        // `.off` answer.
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

    /// Collapsing and expanding a thread around a window read: a pending reply counts in
    /// `root.replyCount` again, so a refusal returns to the server's count without hiding the
    /// replies button; a confirmed own reply is in the server's count already.
    @Test func row_c58_1_reexpandingAfterRereadWithPendingReplyRestoresReplyCount() async {
        // A pending reply.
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

            // The window read returns the server's count.
            model.toggleReplies(of: parent.id)
            #expect(!model.threads[0].isExpanded)
            model.friendsChanged(blocksChanged: ["other"])
            await until { model.windowReadsForTesting >= 1 }
            #expect(!model.threads[0].isExpanded)
            #expect(model.threads[0].didLoadReplies)
            #expect(model.threads[0].root.replyCount == 1)
            #expect(model.threads[0].replies.map(\.id) == [leo.id])

            model.toggleReplies(of: parent.id)
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].replies.map(\.id) == [leo.id, pendingID])
            #expect(model.threads[0].replies.last?.isPending == true)
            #expect(model.threads[0].root.replyCount == 2, "pending reply count is restored on re-expand")

            // No second count without another read.
            model.toggleReplies(of: parent.id)
            model.toggleReplies(of: parent.id)
            #expect(model.threads[0].isExpanded)
            #expect(model.threads[0].root.replyCount == 2)

            // The follow-up read is held, so `remove(_:)` is checked by itself.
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

        // A confirmed reply.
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

        // Nothing changed above the first visible thread.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(b), thread(c), thread(d), thread(x)], visible: visible
        ) == nil)

        // An insertion above it: anchor on `c`.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(x), thread(a), thread(b), thread(c), thread(d)], visible: visible
        ) == c.id)

        // A replacement of the same length above it.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(x), thread(c), thread(d)], visible: visible
        ) == c.id)

        // It was removed: the next surviving visible thread.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(b), thread(d)], visible: visible
        ) == d.id)

        // None survives, or none was visible.
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(a), thread(b)], visible: visible
        ) == nil)
        #expect(SiteCommentsModel.windowScrollAnchor(
            previous: previous, current: [thread(x), thread(a), thread(b), thread(c), thread(d)], visible: []
        ) == nil)

        // The live window read records `previousWindowThreadIDs` right before bumping
        // `windowVersion`.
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
