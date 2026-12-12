#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import Messages
import Testing

/// Site Comments convergence under random interleavings: a fake server holds the truth for one
/// thread; every read, post, delete, and name removal the sheet makes suspends and is processed
/// and delivered in a seeded random order among local posts (with and without mentions), local
/// deletes (deleted, pending then confirmed, pending then refused, early refusal before pending,
/// refused, outside-window), Remove My Name (local and external), blocks and unblocks (from the
/// sheet and from outside), remote changes by others, and overlapping page reads. Once answers
/// are released and events settle, the sheet's rows equal a fresh read of the server truth.
@MainActor
@Suite(.serialized) struct SiteCommentsConvergencePropertyTests {
    nonisolated static let host = "nytimes.com"
    nonisolated static let me = "00000000-0000-7000-8000-000000000001"
    nonisolated static let robin = "00000000-0000-7000-8000-000000000002"
    nonisolated static let leo = "00000000-0000-7000-8000-000000000004"
    nonisolated static let ana = "00000000-0000-7000-8000-000000000009"

    nonisolated static let handles: [String: String] = [me: "me", robin: "robin", leo: "leo", ana: "ana"]
    nonisolated static let names: [String: String?] = [me: "Me", robin: "Robin García", leo: "Leo Brandt", ana: nil]

    /// SplitMix64: one seed, one run (matches `PassportNamesPropertyTests.Random`).
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    }

    nonisolated struct OneAnswer: Sendable {
        var value: (comment: SiteComment, parent: SiteComment?)?
    }

    nonisolated struct LikeAnswer: Sendable {
        var isLiked: Bool
        var count: Int
    }

    enum DeleteMode {
        case deleted
        case pendingConfirm
        case pendingRefuse
        case notDeleted
        case outsideWindowSucceeds
        case outsideWindowFails
    }

    enum PostMode {
        case succeeds
        case failsNotStored
        case failsAfterStored
    }

    @MainActor final class Call {
        enum Kind {
            case read(cursor: String?)
            case replies(parent: UUID, cursor: String?)
            case one(UUID)
            case post(SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, mode: PostMode)
            case setLiked(UUID, Bool, fails: Bool)
            case deleteWithinWindow(UUID, mode: DeleteMode)
            case deleteOutside(UUID, fails: Bool)
            case removeMyName(UUID, account: String)
        }

        let kind: Kind
        var processed: Any?
        var deliverRead: ((Result<SiteCommentsPage, SiteCommentsReadError>) -> Void)?
        var deliverReplies: ((Result<SiteCommentsPage, SiteCommentsActionError>) -> Void)?
        var deliverOne: ((Result<OneAnswer, SiteCommentsReadError>) -> Void)?
        var deliverPost: ((Result<SiteComment, SiteCommentsPostFailure>) -> Void)?
        var deliverLike: ((Result<LikeAnswer, SiteCommentsActionError>) -> Void)?
        var deliverDeleteWindow: ((SiteCommentDeleteOutcome) -> Void)?
        var deliverDeleteOutside: ((Result<Void, SiteCommentsActionError>) -> Void)?
        var deliverRemoveName: ((Result<Void, SiteCommentsActionError>) -> Void)?

        init(_ kind: Kind) { self.kind = kind }
    }

    struct PendingDelete {
        let id: UUID
        let confirm: Bool
    }

    /// Fake server + Messages truth for one thread. Every client call suspends in `calls` so the
    /// driver can process it on the server and deliver its answer in any order.
    @MainActor final class Server {
        var roots: [SiteComment] = []
        var replies: [UUID: [SiteComment]] = [:]
        var blocked: Set<String> = []
        var likedByMe: Set<UUID> = []
        var commentsDeleting: Set<UUID> = []
        var pendingDeletes: [PendingDelete] = []
        /// Refusal events emitted by `MessagesEngine` alongside `.notDeleted` so both delivery
        /// orders race with held rereads (Codex round 51, item 4).
        var pendingRefusalEvents: [UUID] = []
        var calls: [Call] = []
        var pageSize: Int? = nil
        var nextPostMode: PostMode = .succeeds
        var nextDeleteMode: DeleteMode = .deleted
        var nextLikeFails = false
        var outsideDeleteFails: [UUID: Bool] = [:]
        var nextCreated = Date(timeIntervalSince1970: 1_800_000_000)
        var unannouncedRootChange = false
        var unannouncedReplyChange: Set<UUID> = []

        func stamp() -> Date {
            nextCreated = nextCreated.addingTimeInterval(1)
            return nextCreated
        }

        func friends() -> [Friend] {
            [
                Friend(id: SiteCommentsConvergencePropertyTests.robin, handle: "robin", name: "Robin García", conversationID: "dm-robin", isBlocked: blocked.contains(SiteCommentsConvergencePropertyTests.robin)),
                Friend(id: SiteCommentsConvergencePropertyTests.leo, handle: "leo", name: "Leo Brandt", conversationID: "dm-leo", isBlocked: blocked.contains(SiteCommentsConvergencePropertyTests.leo)),
            ]
        }

        func isHidden(_ comment: SiteComment) -> Bool {
            comment.state != .deleted && (comment.authorID.map { blocked.contains($0.lowercased()) } ?? false)
        }

        func forViewer(_ comment: SiteComment) -> SiteComment {
            var copy = comment
            copy.isOwn = copy.state != .deleted && copy.authorID?.lowercased() == SiteCommentsConvergencePropertyTests.me
            copy.isLiked = copy.state == .visible && likedByMe.contains(copy.id)
            return copy
        }

        func freshRoots() -> [SiteComment] {
            roots.filter { !isHidden($0) }.map(forViewer)
        }

        func freshReplies(for parent: UUID) -> [SiteComment] {
            (replies[parent] ?? []).filter { !isHidden($0) }.map(forViewer)
        }

        /// Production `/one` semantics (`server/internal/comments/read.go:343-353`): returns nil
        /// for a non-visible root (including deleted roots with surviving replies), while
        /// returning a visible reply paired with its (possibly deleted) parent (Codex round 51,
        /// item 1).
        func freshOne(_ id: UUID) -> (comment: SiteComment, parent: SiteComment?)? {
            if let root = roots.first(where: { $0.id == id }) {
                return root.state == .visible ? (forViewer(root), nil) : nil
            }
            for (parentID, list) in replies {
                if let reply = list.first(where: { $0.id == id }), let parent = roots.first(where: { $0.id == parentID }) {
                    guard reply.state == .visible else { return nil }
                    return (forViewer(reply), forViewer(parent))
                }
            }
            return nil
        }

        // MARK: Server mutations (matching server rules in docs/research/comment-mentions-design.md)

        func applyPost(_ comment: SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?) -> Result<SiteComment, SiteCommentsPostFailure> {
            // Idempotent retry by comment id (matches `server/internal/comments/write.go:169`).
            if let existing = roots.first(where: { $0.id == comment.id }) { return .success(forViewer(existing)) }
            for list in replies.values {
                if let existing = list.first(where: { $0.id == comment.id }) { return .success(forViewer(existing)) }
            }
            if let parent {
                guard let rootIndex = roots.firstIndex(where: { $0.id == parent }), !isHidden(roots[rootIndex]) else {
                    return .failure(.changed(.gone))
                }
            }
            var stored = comment
            stored.isPending = false
            if stored.authorID == nil { stored.authorID = SiteCommentsConvergencePropertyTests.me }
            let author = stored.authorID?.lowercased()
            // Keep only eligible (unblocked friend) mentions.
            if let mentioning {
                stored.mentions = mentioning.mentions.compactMap { out in
                    let target = out.accountID.lowercased()
                    guard target != author, !blocked.contains(target),
                          target == SiteCommentsConvergencePropertyTests.robin || target == SiteCommentsConvergencePropertyTests.leo
                    else { return nil }
                    return SiteCommentMention(
                        accountID: target, handle: SiteCommentsConvergencePropertyTests.handles[target],
                        start: out.start, length: out.length, name: out.name
                    )
                }
            } else {
                stored.mentions = stored.mentions.filter { !blocked.contains($0.accountID.lowercased()) }
            }
            if let parent, let index = roots.firstIndex(where: { $0.id == parent }) {
                stored.created = stamp()
                replies[parent, default: []].append(stored)
                roots[index].replyCount = replies[parent]?.count ?? 0
            } else {
                stored.created = stamp()
                roots.insert(stored, at: 0)
            }
            return .success(forViewer(stored))
        }

        func applyDelete(_ id: UUID) {
            likedByMe.remove(id)
            if let index = roots.firstIndex(where: { $0.id == id }) {
                let hasReplies = !(replies[id]?.isEmpty ?? true)
                if hasReplies {
                    roots[index].state = .deleted
                    roots[index].authorID = nil
                    roots[index].handle = nil
                    roots[index].body = ""
                    roots[index].isOwn = false
                    roots[index].isLiked = false
                    roots[index].likeCount = 0
                    roots[index].mentions = []
                    roots[index].replyCount = replies[id]?.count ?? 0
                } else {
                    roots.remove(at: index)
                    replies[id] = nil
                }
                return
            }
            for (parentID, var list) in replies {
                if let replyIndex = list.firstIndex(where: { $0.id == id }) {
                    list.remove(at: replyIndex)
                    replies[parentID] = list
                    if let rootIndex = roots.firstIndex(where: { $0.id == parentID }) {
                        roots[rootIndex].replyCount = list.count
                        if roots[rootIndex].state == .deleted, list.isEmpty {
                            roots.remove(at: rootIndex)
                            replies[parentID] = nil
                        }
                    }
                    return
                }
            }
        }

        func applyRemoveName(from id: UUID, account: String) {
            let account = account.lowercased()
            if let index = roots.firstIndex(where: { $0.id == id }) {
                roots[index].mentions.removeAll { $0.accountID.lowercased() == account }
                return
            }
            for (parentID, var list) in replies {
                if let index = list.firstIndex(where: { $0.id == id }) {
                    list[index].mentions.removeAll { $0.accountID.lowercased() == account }
                    replies[parentID] = list
                    return
                }
            }
        }

        /// Block by `me`: permanently deletes mentions between `me` and `account` (§1.2) and adds
        /// `account` to `blocked`.
        func applyBlock(_ account: String) {
            let account = account.lowercased()
            let me = SiteCommentsConvergencePropertyTests.me
            blocked.insert(account)
            func strip(_ comment: inout SiteComment) {
                let author = comment.authorID?.lowercased()
                if author == me { comment.mentions.removeAll { $0.accountID.lowercased() == account } }
                if author == account { comment.mentions.removeAll { $0.accountID.lowercased() == me } }
            }
            for i in roots.indices { strip(&roots[i]) }
            for parentID in Array(replies.keys) {
                var list = replies[parentID] ?? []
                for i in list.indices { strip(&list[i]) }
                replies[parentID] = list
            }
        }

        func applyUnblock(_ account: String) {
            blocked.remove(account.lowercased())
        }

        func applySetLiked(_ liked: Bool, comment id: UUID) -> Result<LikeAnswer, SiteCommentsActionError> {
            if let index = roots.firstIndex(where: { $0.id == id }) {
                guard roots[index].state == .visible else { return .failure(.changed(.gone)) }
                if liked {
                    if likedByMe.insert(id).inserted { roots[index].likeCount += 1 }
                } else if likedByMe.remove(id) != nil {
                    roots[index].likeCount = max(0, roots[index].likeCount - 1)
                }
                return .success(LikeAnswer(isLiked: liked, count: roots[index].likeCount))
            }
            for (parentID, var list) in replies {
                if let index = list.firstIndex(where: { $0.id == id }) {
                    guard list[index].state == .visible else { return .failure(.changed(.gone)) }
                    if liked {
                        if likedByMe.insert(id).inserted { list[index].likeCount += 1 }
                    } else if likedByMe.remove(id) != nil {
                        list[index].likeCount = max(0, list[index].likeCount - 1)
                    }
                    replies[parentID] = list
                    return .success(LikeAnswer(isLiked: liked, count: list[index].likeCount))
                }
            }
            return .failure(.changed(.gone))
        }

        func applyRemotePost(by author: String, parent: UUID?, text: String, mentioning target: String?) {
            let handle = SiteCommentsConvergencePropertyTests.handles[author]!
            var mentions: [SiteCommentMention] = []
            var body = text
            if let target, target != author, !blocked.contains(target),
               let targetHandle = SiteCommentsConvergencePropertyTests.handles[target] {
                let prefix = "@\(targetHandle)"
                body = "\(prefix) \(text)"
                mentions = [SiteCommentMention(
                    accountID: target, handle: targetHandle, start: 0, length: (prefix as NSString).length,
                    name: SiteCommentsConvergencePropertyTests.names[target] ?? nil
                )]
            }
            let comment = SiteComment(authorID: author, handle: handle, isOwn: false, body: body, created: stamp(), mentions: mentions)
            if let parent, let index = roots.firstIndex(where: { $0.id == parent }) {
                replies[parent, default: []].append(comment)
                roots[index].replyCount = replies[parent]?.count ?? 0
                unannouncedReplyChange.insert(parent)
            } else {
                roots.insert(comment, at: 0)
                unannouncedRootChange = true
            }
        }

        // MARK: Enqueueing client calls

        func enqueueRead(cursor: String?) async -> Result<SiteCommentsPage, SiteCommentsReadError> {
            unannouncedRootChange = false
            unannouncedReplyChange.removeAll()
            let call = Call(.read(cursor: cursor))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverRead = { done.resume(returning: $0) } }
        }

        func enqueueReplies(parent: UUID, cursor: String?) async -> Result<SiteCommentsPage, SiteCommentsActionError> {
            unannouncedReplyChange.remove(parent)
            let call = Call(.replies(parent: parent, cursor: cursor))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverReplies = { done.resume(returning: $0) } }
        }

        func enqueueOne(_ id: UUID) async -> Result<OneAnswer, SiteCommentsReadError> {
            let call = Call(.one(id))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverOne = { done.resume(returning: $0) } }
        }

        func enqueuePost(
            _ comment: SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?
        ) async -> Result<SiteComment, SiteCommentsPostFailure> {
            let mode = nextPostMode
            nextPostMode = .succeeds
            let call = Call(.post(comment, parent: parent, replyTo: replyTo, mentioning: mentioning, mode: mode))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverPost = { done.resume(returning: $0) } }
        }

        func enqueueSetLiked(_ liked: Bool, comment id: UUID) async -> Result<LikeAnswer, SiteCommentsActionError> {
            let fails = nextLikeFails
            nextLikeFails = false
            let call = Call(.setLiked(id, liked, fails: fails))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverLike = { done.resume(returning: $0) } }
        }

        func enqueueDeleteWithinWindow(_ id: UUID) async -> SiteCommentDeleteOutcome {
            let mode = nextDeleteMode
            nextDeleteMode = .deleted
            let call = Call(.deleteWithinWindow(id, mode: mode))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverDeleteWindow = { done.resume(returning: $0) } }
        }

        func enqueueDeleteOutside(_ id: UUID) async -> Result<Void, SiteCommentsActionError> {
            let fails = outsideDeleteFails.removeValue(forKey: id) ?? false
            let call = Call(.deleteOutside(id, fails: fails))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverDeleteOutside = { done.resume(returning: $0) } }
        }

        func enqueueRemoveMyName(_ id: UUID, account: String) async -> Result<Void, SiteCommentsActionError> {
            let call = Call(.removeMyName(id, account: account))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverRemoveName = { done.resume(returning: $0) } }
        }

        // MARK: Processing and delivering held calls

        func process(_ call: Call) {
            switch call.kind {
            case .read(let cursor):
                let all = roots.map(forViewer)
                if let pageSize {
                    let start = cursor.flatMap(Int.init) ?? 0
                    let slice = start < all.count ? Array(all[start..<min(start + pageSize, all.count)]) : []
                    let next = start + pageSize < all.count ? String(start + pageSize) : nil
                    call.processed = Result<SiteCommentsPage, SiteCommentsReadError>.success(
                        SiteCommentsPage(comments: slice, next: next, isReadOnly: false, mentionsOn: true)
                    )
                } else {
                    call.processed = Result<SiteCommentsPage, SiteCommentsReadError>.success(
                        SiteCommentsPage(comments: all, next: nil, isReadOnly: false, mentionsOn: true)
                    )
                }
            case .replies(let parent, _):
                if roots.contains(where: { $0.id == parent }) {
                    call.processed = Result<SiteCommentsPage, SiteCommentsActionError>.success(
                        SiteCommentsPage(comments: (replies[parent] ?? []).map(forViewer), next: nil, isReadOnly: false, mentionsOn: true)
                    )
                } else {
                    call.processed = Result<SiteCommentsPage, SiteCommentsActionError>.failure(.changed(.gone))
                }
            case .one(let id):
                call.processed = Result<OneAnswer, SiteCommentsReadError>.success(OneAnswer(value: freshOne(id)))
            case .post(let comment, let parent, let replyTo, let mentioning, let mode):
                switch mode {
                case .succeeds:
                    call.processed = applyPost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning)
                case .failsNotStored:
                    call.processed = Result<SiteComment, SiteCommentsPostFailure>.failure(.offline)
                case .failsAfterStored:
                    _ = applyPost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning)
                    call.processed = Result<SiteComment, SiteCommentsPostFailure>.failure(.offline)
                }
            case .setLiked(let id, let liked, let fails):
                if fails {
                    call.processed = Result<LikeAnswer, SiteCommentsActionError>.failure(.offline)
                } else {
                    call.processed = applySetLiked(liked, comment: id)
                }
            case .deleteWithinWindow(let id, let mode):
                switch mode {
                case .deleted:
                    applyDelete(id)
                    call.processed = SiteCommentDeleteOutcome.deleted
                case .pendingConfirm:
                    commentsDeleting.insert(id)
                    pendingDeletes.append(PendingDelete(id: id, confirm: true))
                    call.processed = SiteCommentDeleteOutcome.pending
                case .pendingRefuse:
                    commentsDeleting.insert(id)
                    pendingDeletes.append(PendingDelete(id: id, confirm: false))
                    call.processed = SiteCommentDeleteOutcome.pending
                case .notDeleted:
                    // Production MessagesEngine emits `commentDeleteRefused` and returns
                    // `.notDeleted` (Codex round 51, item 4).
                    pendingRefusalEvents.append(id)
                    call.processed = SiteCommentDeleteOutcome.notDeleted(.server)
                case .outsideWindowSucceeds:
                    outsideDeleteFails[id] = false
                    call.processed = SiteCommentDeleteOutcome.outsideWindow
                case .outsideWindowFails:
                    outsideDeleteFails[id] = true
                    call.processed = SiteCommentDeleteOutcome.outsideWindow
                }
            case .deleteOutside(let id, let fails):
                if fails {
                    call.processed = Result<Void, SiteCommentsActionError>.failure(.server)
                } else {
                    applyDelete(id)
                    call.processed = Result<Void, SiteCommentsActionError>.success(())
                }
            case .removeMyName(let id, let account):
                applyRemoveName(from: id, account: account)
                call.processed = Result<Void, SiteCommentsActionError>.success(())
            }
        }

        func deliver(_ call: Call) {
            calls.removeAll { $0 === call }
            switch call.kind {
            case .read:
                call.deliverRead?(call.processed as! Result<SiteCommentsPage, SiteCommentsReadError>)
            case .replies:
                call.deliverReplies?(call.processed as! Result<SiteCommentsPage, SiteCommentsActionError>)
            case .one:
                call.deliverOne?(call.processed as! Result<OneAnswer, SiteCommentsReadError>)
            case .post:
                call.deliverPost?(call.processed as! Result<SiteComment, SiteCommentsPostFailure>)
            case .setLiked:
                call.deliverLike?(call.processed as! Result<LikeAnswer, SiteCommentsActionError>)
            case .deleteWithinWindow:
                call.deliverDeleteWindow?(call.processed as! SiteCommentDeleteOutcome)
            case .deleteOutside:
                call.deliverDeleteOutside?(call.processed as! Result<Void, SiteCommentsActionError>)
            case .removeMyName:
                call.deliverRemoveName?(call.processed as! Result<Void, SiteCommentsActionError>)
            }
        }
    }

    // MARK: One seeded run

    private func seedServer(_ server: Server) {
        let robinM = SiteCommentMention(accountID: Self.robin, handle: "robin", start: 6, length: 6, name: "Robin García")
        let leoM = SiteCommentMention(accountID: Self.leo, handle: "leo", start: 17, length: 4, name: "Leo Brandt")
        let meM0 = SiteCommentMention(accountID: Self.me, handle: "me", start: 0, length: 3, name: "Me")
        let root1 = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "hello @robin and @leo", created: server.stamp(),
            replyCount: 2, mentions: [robinM, leoM]
        )
        let reply1 = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "reply @robin", created: server.stamp(),
            mentions: [SiteCommentMention(accountID: Self.robin, handle: "robin", start: 6, length: 6, name: "Robin García")]
        )
        let reply2 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "@me thanks", created: server.stamp(),
            mentions: [meM0]
        )
        let root2 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "@me from robin", created: server.stamp(),
            replyCount: 1, mentions: [meM0]
        )
        let reply3 = SiteComment(
            authorID: Self.ana, handle: "ana", isOwn: false, body: "@me hey", created: server.stamp(),
            mentions: [meM0]
        )
        let root3 = SiteComment(
            authorID: Self.ana, handle: "ana", isOwn: false, body: "@me and @robin", created: server.stamp(),
            mentions: [meM0, SiteCommentMention(accountID: Self.robin, handle: "robin", start: 8, length: 6, name: "Robin García")]
        )
        server.roots = [root1, root2, root3]
        server.replies = [root1.id: [reply1, reply2], root2.id: [reply3]]
    }

    private func run(seed: UInt64, steps: Int, allowUnannouncedRemote: Bool) async -> String? {
        var random = Random(state: seed)
        let server = Server()
        seedServer(server)
        let client = SiteCommentsConvergenceClient(server: server)
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "me", hasConversations: true), client: client,
            tintHold: .milliseconds(1)
        )
        model.mentionFriends = { server.friends() }
        model.ownAccountID = { Self.me }
        model.isDeleting = { server.commentsDeleting.contains($0) }
        model.isBlocked = { server.blocked.contains($0.lowercased()) }
        model.onBlock = { comment in
            if let author = comment.authorID { server.applyBlock(author) }
            return true
        }
        // Attach the field once so posts can carry mention tokens without a window.
        let field = model.field
        var log: [String] = []
        var postNumber = 0

        func yieldTurns() async { for _ in 0..<20 { await Task.yield() } }

        func drainCalls(randomly: Bool) async -> Bool {
            for _ in 0..<400 {
                await yieldTurns()
                guard !server.calls.isEmpty else { return true }
                let call = randomly ? server.calls[random.below(server.calls.count)] : server.calls[0]
                if call.processed == nil { server.process(call) }
                server.deliver(call)
            }
            return server.calls.isEmpty
        }

        // Initial load and expand the first thread so replies participate from the start.
        let initialLoad = Task { await model.load() }
        guard await drainCalls(randomly: false) else { model.close(); return "seed \(seed): initial load never settled" }
        await initialLoad.value
        if let first = model.threads.first {
            model.toggleReplies(of: first.id)
            guard await drainCalls(randomly: false) else { model.close(); return "seed \(seed): initial replies never settled" }
        }

        func allLoaded() -> [SiteComment] {
            model.threads.flatMap { [$0.root] + $0.replies }
        }

        for _ in 0..<steps {
            let roll = random.below(100)
            switch roll {
            case ..<14:
                // Local Post, or an unchanged Try Again retry after a failed Post (including lost
                // responses where the server stored the comment; Codex round 51, item 3).
                guard !model.isPosting else { continue }
                if model.postFailure != nil, model.canPost, random.chance(70) {
                    let postModeRoll = random.below(100)
                    server.nextPostMode = postModeRoll < 60 ? .succeeds : (postModeRoll < 80 ? .failsNotStored : .failsAfterStored)
                    log.append("retryPost(\(server.nextPostMode))")
                    model.post()
                    break
                }
                model.cancelReply()
                let visibleRoots = model.threads.map(\.root).filter { $0.state == .visible && !$0.isPending && $0.handle != nil }
                if !visibleRoots.isEmpty, random.chance(45) {
                    model.reply(to: visibleRoots[random.below(visibleRoots.count)])
                }
                postNumber += 1
                let unblockedFriends = server.friends().filter { !$0.isBlocked }
                if !unblockedFriends.isEmpty, random.chance(60) {
                    let picked = unblockedFriends[random.below(unblockedFriends.count)]
                    let cf = CommentFriend(accountID: picked.id, handle: picked.handle, name: picked.name)
                    let text = "p\(postNumber) \(cf.insertion)"
                    let range = (text as NSString).range(of: cf.insertion)
                    field.setText(text, tokens: [CommentToken(range: range, friend: cf)])
                    field.onChange(field.text)
                } else {
                    let text = "plain \(postNumber)"
                    field.setText(text)
                    field.onChange(field.text)
                }
                let postModeRoll = random.below(100)
                server.nextPostMode = postModeRoll < 60 ? .succeeds : (postModeRoll < 78 ? .failsNotStored : .failsAfterStored)
                log.append("post(\(server.nextPostMode))")
                model.post()

            case ..<25:
                // Local Delete of an own loaded comment (including roots with surviving replies).
                let own = allLoaded().filter { model.canDelete($0) }
                guard !own.isEmpty else { continue }
                let target = own[random.below(own.count)]
                let modes: [DeleteMode] = [.deleted, .pendingConfirm, .pendingRefuse, .notDeleted, .outsideWindowSucceeds, .outsideWindowFails]
                let mode = modes[random.below(modes.count)]
                server.nextDeleteMode = mode
                log.append("delete \(short(target.id)) \(mode)")
                model.delete(target)

            case ..<33:
                // Settle one pending Delete or deliver a queued refusal event (both orders with
                // direct `.notDeleted` and held rereads; Codex round 51, item 4).
                if !server.pendingRefusalEvents.isEmpty, server.pendingDeletes.isEmpty || random.chance(50) {
                    let id = server.pendingRefusalEvents.remove(at: random.below(server.pendingRefusalEvents.count))
                    log.append("refusalEvent \(short(id))")
                    model.deleteRefused(id)
                } else if !server.pendingDeletes.isEmpty {
                    let pending = server.pendingDeletes.remove(at: random.below(server.pendingDeletes.count))
                    server.commentsDeleting.remove(pending.id)
                    model.deletingChanged(server.commentsDeleting)
                    if pending.confirm {
                        server.applyDelete(pending.id)
                        log.append("deleteConfirmed \(short(pending.id))")
                        model.deleteConfirmed(pending.id)
                    } else {
                        log.append("deleteRefused \(short(pending.id))")
                        model.deleteRefused(pending.id)
                    }
                }

            case ..<41:
                // Remove My Name (local or external from Passport/Messages).
                let mentioningMe = allLoaded().filter { model.canRemoveMyName($0) }
                guard !mentioningMe.isEmpty else { continue }
                let target = mentioningMe[random.below(mentioningMe.count)]
                if random.chance(50) {
                    log.append("removeMyName \(short(target.id))")
                    model.removeMyName(from: target)
                } else {
                    server.applyRemoveName(from: target.id, account: Self.me)
                    log.append("nameRemoved \(short(target.id))")
                    model.nameRemoved(from: target.id, account: Self.me)
                }

            case ..<49:
                // Like or unlike a loaded comment (interleaved with rereads, name removals, blocks
                // and deletes; Codex round 51, item 6).
                let likeable = allLoaded().filter { model.showsHeart($0) }
                guard !likeable.isEmpty else { continue }
                let target = likeable[random.below(likeable.count)]
                server.nextLikeFails = random.chance(20)
                log.append("toggleLike \(short(target.id))")
                model.toggleLike(target)

            case ..<59:
                // Block or unblock a friend (from the sheet or from outside, including unblocks
                // with hidden comments in the no-refresh suite; Codex round 51, item 2).
                let friendID = random.chance(60) ? Self.robin : Self.leo
                if !server.blocked.contains(friendID) {
                    let byFriend = allLoaded().filter { $0.state == .visible && !$0.isPending && $0.authorID?.lowercased() == friendID }
                    if !byFriend.isEmpty, random.chance(50) {
                        log.append("sheetBlock \(Self.handles[friendID]!)")
                        model.block(byFriend[0])
                    } else {
                        server.applyBlock(friendID)
                        log.append("outsideBlock \(Self.handles[friendID]!)")
                        model.friendsChanged(blocksChanged: [friendID])
                    }
                } else {
                    server.applyUnblock(friendID)
                    if random.chance(50) {
                        log.append("outsideUnblock \(Self.handles[friendID]!)")
                        model.friendsChanged(blocksChanged: [friendID])
                    } else {
                        log.append("sheetUnblock \(Self.handles[friendID]!)")
                        model.friendsChanged()
                    }
                }

            case ..<66:
                // Remote delete of own comment (another sheet) or remote post/delete by others.
                if random.chance(40) {
                    let own = (server.roots + server.replies.values.flatMap { $0 }).filter {
                        $0.state == .visible && $0.authorID?.lowercased() == Self.me && !server.commentsDeleting.contains($0.id)
                    }
                    guard !own.isEmpty else { continue }
                    let target = own[random.below(own.count)]
                    server.applyDelete(target.id)
                    log.append("otherSheetDelete \(short(target.id))")
                    model.deleteConfirmed(target.id)
                } else if allowUnannouncedRemote {
                    if random.chance(50) {
                        let author = random.chance(50) ? Self.ana : Self.robin
                        let parent = (!server.roots.isEmpty && random.chance(45)) ? server.roots[random.below(server.roots.count)].id : nil
                        let mentionTarget = random.chance(50) ? Self.me : nil
                        postNumber += 1
                        server.applyRemotePost(by: author, parent: parent, text: "remote \(postNumber)", mentioning: mentionTarget)
                        log.append("remotePost \(Self.handles[author]!)")
                    } else {
                        let others = (server.roots + server.replies.values.flatMap { $0 }).filter {
                            $0.state == .visible && $0.authorID?.lowercased() != Self.me
                        }
                        guard !others.isEmpty else { continue }
                        let target = others[random.below(others.count)]
                        let isReply = !server.roots.contains { $0.id == target.id }
                        let parentID = isReply ? server.replies.first { $0.value.contains { $0.id == target.id } }?.key : nil
                        server.applyDelete(target.id)
                        if let parentID {
                            server.unannouncedReplyChange.insert(parentID)
                        } else {
                            server.unannouncedRootChange = true
                        }
                        log.append("remoteDelete \(short(target.id))")
                    }
                }

            case ..<73:
                // Page read (top-level refresh or replies load).
                if random.chance(50) {
                    log.append("load")
                    Task { await model.load() }
                } else if !model.threads.isEmpty {
                    let thread = model.threads[random.below(model.threads.count)]
                    if !thread.isExpanded {
                        log.append("toggleReplies \(short(thread.id))")
                        model.toggleReplies(of: thread.id)
                    }
                }

            default:
                // Process or deliver one held call in random order.
                guard !server.calls.isEmpty else { continue }
                let call = server.calls[random.below(server.calls.count)]
                if call.processed == nil {
                    server.process(call)
                    log.append("process \(describe(call))")
                    if random.chance(35) {
                        server.deliver(call)
                        log.append("  deliver")
                    }
                } else {
                    server.deliver(call)
                    log.append("deliver \(describe(call))")
                }
            }
            await yieldTurns()
        }

        // Settle phase: first finish all pending Deletes (while earlier calls may still be held).
        while !server.pendingDeletes.isEmpty {
            let pending = server.pendingDeletes.remove(at: random.below(server.pendingDeletes.count))
            server.commentsDeleting.remove(pending.id)
            model.deletingChanged(server.commentsDeleting)
            if pending.confirm {
                server.applyDelete(pending.id)
                log.append("settle deleteConfirmed \(short(pending.id))")
                model.deleteConfirmed(pending.id)
            } else {
                log.append("settle deleteRefused \(short(pending.id))")
                model.deleteRefused(pending.id)
            }
            await yieldTurns()
        }

        // If unannounced remote mutations (posts/deletes by others) happened after the last page
        // read, start a page read WHILE earlier delayed answers are still held so the new read
        // races them rather than masking bugs after settling.
        let expandedWithUnannounced = model.threads.contains { $0.didLoadReplies && server.unannouncedReplyChange.contains($0.id) }
        if allowUnannouncedRemote, server.unannouncedRootChange || expandedWithUnannounced {
            log.append("settle overlapping load")
            Task { await model.load() }
            await yieldTurns()
        }

        // Release all held calls, refusal events and newly spawned rereads in random order until
        // completely idle.
        for _ in 0..<1_000 {
            await yieldTurns()
            if !server.pendingRefusalEvents.isEmpty, server.calls.isEmpty || random.chance(35) {
                let id = server.pendingRefusalEvents.remove(at: random.below(server.pendingRefusalEvents.count))
                log.append("settle refusalEvent \(short(id))")
                model.deleteRefused(id)
                continue
            }
            if server.calls.isEmpty {
                // Also handle any pendingDeletes spawned while processing late `.pending` deletes.
                if !server.pendingDeletes.isEmpty {
                    let pending = server.pendingDeletes.removeFirst()
                    server.commentsDeleting.remove(pending.id)
                    model.deletingChanged(server.commentsDeleting)
                    if pending.confirm {
                        server.applyDelete(pending.id)
                        model.deleteConfirmed(pending.id)
                    } else {
                        model.deleteRefused(pending.id)
                    }
                    continue
                }
                break
            }
            let call = server.calls[random.below(server.calls.count)]
            if call.processed == nil { server.process(call) }
            server.deliver(call)
            log.append("settle \(describe(call))")
        }
        await yieldTurns()
        defer { model.close() }
        guard server.calls.isEmpty, server.pendingDeletes.isEmpty, server.pendingRefusalEvents.isEmpty else {
            return "seed \(seed): never settled (\(server.calls.count) calls, \(server.pendingDeletes.count) pending deletes, \(server.pendingRefusalEvents.count) refusal events)\nsteps: \(log.joined(separator: "; "))"
        }

        // Verify the sheet's rows equal a fresh read of the server truth.
        if let mismatch = compare(model: model, server: server) {
            return "seed \(seed): \(mismatch)\nsteps: \(log.joined(separator: "; "))"
        }
        return nil
    }

    /// Seeded run for a shared reply whose parent is outside the first page, racing a held
    /// `/one(reply)` response against Passport name removal on that parent, parent deletion,
    /// likes, blocks/unblocks and paging (Codex round 51, item 5).
    private func runSharedReplyOutsideFirstPage(seed: UInt64) async -> String? {
        var random = Random(state: seed)
        let server = Server()
        server.pageSize = 2
        seedServer(server)
        let meM0 = SiteCommentMention(accountID: Self.me, handle: "me", start: 0, length: 3, name: "Me")
        let deleteParentScenario = random.chance(25)
        let root4 = SiteComment(
            authorID: deleteParentScenario ? Self.me : Self.ana,
            handle: deleteParentScenario ? "me" : "ana",
            isOwn: deleteParentScenario,
            body: deleteParentScenario ? "my page 2 parent" : "@me on page 2",
            created: server.stamp(),
            replyCount: 2,
            mentions: deleteParentScenario ? [] : [meM0]
        )
        let reply4 = SiteComment(authorID: Self.leo, handle: "leo", isOwn: false, body: "shared reply", created: server.stamp())
        let reply5 = SiteComment(authorID: Self.robin, handle: "robin", isOwn: false, body: "robin reply", created: server.stamp())
        server.roots.append(root4)
        server.replies[root4.id] = [reply4, reply5]

        let client = SiteCommentsConvergenceClient(server: server)
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "me", hasConversations: true), client: client,
            openAt: reply4.id, tintHold: .milliseconds(1)
        )
        model.mentionFriends = { server.friends() }
        model.ownAccountID = { Self.me }
        model.isDeleting = { server.commentsDeleting.contains($0) }
        model.isBlocked = { server.blocked.contains($0.lowercased()) }
        model.onBlock = { comment in
            if let author = comment.authorID { server.applyBlock(author) }
            return true
        }
        _ = model.field
        var log: [String] = []

        func yieldTurns() async { for _ in 0..<20 { await Task.yield() } }

        let initialLoad = Task { await model.load() }
        // Deliver the first top-level page (which excludes `root4`).
        for _ in 0..<40 {
            await yieldTurns()
            if let readCall = server.calls.first(where: { if case .read = $0.kind { true } else { false } }) {
                server.process(readCall)
                server.deliver(readCall)
                log.append("page1")
                break
            }
        }
        // Wait for `open(at: reply4.id)` to issue `/one(reply4)` and snapshot the stale parent.
        var heldReplyOne: Call?
        for _ in 0..<40 {
            await yieldTurns()
            if let oneCall = server.calls.first(where: { if case .one(let id) = $0.kind { id == reply4.id } else { false } }) {
                server.process(oneCall)
                heldReplyOne = oneCall
                log.append("hold one(reply4)")
                break
            }
        }
        guard let heldReplyOne else { model.close(); return "seed \(seed): open(at:) never asked for one(reply4)" }

        // While `/one(reply4)` is held, mutate `root4` externally (Passport name removal or another
        // sheet's delete) and optionally let its newer parent reread finish first.
        if deleteParentScenario {
            server.applyDelete(root4.id)
            log.append("deleteConfirmed(root4)")
            model.deleteConfirmed(root4.id)
        } else {
            server.applyRemoveName(from: root4.id, account: Self.me)
            log.append("nameRemoved(root4)")
            model.nameRemoved(from: root4.id, account: Self.me)
        }
        await yieldTurns()
        if random.chance(60) {
            for _ in 0..<20 {
                await yieldTurns()
                let parentCalls = server.calls.filter { $0 !== heldReplyOne }
                guard let call = parentCalls.first else { break }
                if call.processed == nil { server.process(call) }
                server.deliver(call)
                log.append("early \(describe(call))")
            }
        }

        // Mix random actions (likes, robin blocks/unblocks, loadMore, call deliveries including
        // releasing `heldReplyOne`) before settling.
        for _ in 0..<25 {
            let roll = random.below(100)
            switch roll {
            case ..<18:
                let likeable = model.threads.flatMap { [$0.root] + $0.replies }.filter { model.showsHeart($0) }
                if !likeable.isEmpty {
                    let target = likeable[random.below(likeable.count)]
                    log.append("toggleLike \(short(target.id))")
                    model.toggleLike(target)
                }
            case ..<34:
                if !server.blocked.contains(Self.robin) {
                    server.applyBlock(Self.robin)
                    log.append("block robin")
                    model.friendsChanged(blocksChanged: [Self.robin])
                } else {
                    server.applyUnblock(Self.robin)
                    log.append("unblock robin")
                    model.friendsChanged(blocksChanged: [Self.robin])
                }
            case ..<44:
                if model.hasMore {
                    log.append("loadMore")
                    model.loadMore()
                }
            default:
                guard !server.calls.isEmpty else { continue }
                let call = server.calls[random.below(server.calls.count)]
                if call.processed == nil {
                    server.process(call)
                    log.append("process \(describe(call))")
                    if random.chance(40) { server.deliver(call); log.append("  deliver") }
                } else {
                    server.deliver(call)
                    log.append("deliver \(describe(call))")
                }
            }
            await yieldTurns()
        }

        for _ in 0..<600 {
            await yieldTurns()
            guard !server.calls.isEmpty else { break }
            let call = server.calls[random.below(server.calls.count)]
            if call.processed == nil { server.process(call) }
            server.deliver(call)
            log.append("settle \(describe(call))")
        }
        await initialLoad.value
        await yieldTurns()
        defer { model.close() }
        guard server.calls.isEmpty else {
            return "seed \(seed): never settled (\(server.calls.count) calls)\nsteps: \(log.joined(separator: "; "))"
        }

        // Verify unique ids and that every loaded row matches server truth, including `root4`
        // having its updated mentions/placeholder and `reply4` placed beneath it.
        guard model.phase == .thread else { return "seed \(seed): phase \(model.phase)" }
        let expectedRoots = server.freshRoots()
        let expectedByID = Dictionary(uniqueKeysWithValues: expectedRoots.map { ($0.id, $0) })
        var allIDs: Set<UUID> = []
        for thread in model.threads {
            if !allIDs.insert(thread.id).inserted { return "seed \(seed): duplicate id \(short(thread.id))\nsteps: \(log.joined(separator: "; "))" }
            guard let expected = expectedByID[thread.id] else {
                return "seed \(seed): unexpected root \(short(thread.id))\nsteps: \(log.joined(separator: "; "))"
            }
            if let diff = compareComment(thread.root, expected, label: "root \(short(thread.id))") {
                return "seed \(seed): \(diff)\nsteps: \(log.joined(separator: "; "))"
            }
            let expectedReplies = server.freshReplies(for: thread.id)
            let expectedReplyByID = Dictionary(uniqueKeysWithValues: expectedReplies.map { ($0.id, $0) })
            for reply in thread.replies {
                if !allIDs.insert(reply.id).inserted { return "seed \(seed): duplicate id \(short(reply.id))\nsteps: \(log.joined(separator: "; "))" }
                guard let expectedReply = expectedReplyByID[reply.id] else {
                    return "seed \(seed): unexpected reply \(short(reply.id))\nsteps: \(log.joined(separator: "; "))"
                }
                if let diff = compareComment(reply, expectedReply, label: "reply \(short(reply.id))") {
                    return "seed \(seed): \(diff)\nsteps: \(log.joined(separator: "; "))"
                }
            }
        }
        if !model.hasMore, Set(model.threads.map(\.id)) != Set(expectedRoots.map(\.id)) {
            return "seed \(seed): full roots mismatch\nsteps: \(log.joined(separator: "; "))"
        }
        guard let placed = model.threads.first(where: { $0.id == root4.id }) else {
            return "seed \(seed): opened parent root4 missing\nsteps: \(log.joined(separator: "; "))"
        }
        if !placed.replies.contains(where: { $0.id == reply4.id }) {
            return "seed \(seed): opened reply4 missing under root4\nsteps: \(log.joined(separator: "; "))"
        }
        return nil
    }

    private func compare(model: SiteCommentsModel, server: Server) -> String? {
        guard model.phase == .thread else { return "phase is \(model.phase), expected .thread" }
        let expectedRoots = server.freshRoots()
        let actualRootIDs = model.threads.map(\.id)
        var allIDs: Set<UUID> = []
        for thread in model.threads {
            if !allIDs.insert(thread.id).inserted { return "duplicate id across threads: \(short(thread.id))" }
            for reply in thread.replies {
                if !allIDs.insert(reply.id).inserted { return "duplicate id across threads: \(short(reply.id))" }
            }
        }
        if Set(actualRootIDs) != Set(expectedRoots.map(\.id)) {
            return "root ids mismatch: sheet=\(actualRootIDs.map(short)) truth=\(expectedRoots.map(\.id).map(short))"
        }
        let expectedRootByID = Dictionary(uniqueKeysWithValues: expectedRoots.map { ($0.id, $0) })
        for thread in model.threads {
            let expected = expectedRootByID[thread.id]!
            if let diff = compareComment(thread.root, expected, label: "root \(short(thread.id))") { return diff }
            let expectedReplies = server.freshReplies(for: thread.id)
            let expectedReplyByID = Dictionary(uniqueKeysWithValues: expectedReplies.map { ($0.id, $0) })
            let actualReplyIDs = thread.replies.map(\.id)
            if Set(actualReplyIDs).count != actualReplyIDs.count {
                return "duplicate replies under \(short(thread.id)): \(actualReplyIDs.map(short))"
            }
            // Every shown reply must belong under this parent and match truth.
            for reply in thread.replies {
                guard let expectedReply = expectedReplyByID[reply.id] else {
                    return "unexpected reply \(short(reply.id)) under \(short(thread.id)); truth has \(expectedReplies.map(\.id).map(short))"
                }
                if let diff = compareComment(reply, expectedReply, label: "reply \(short(reply.id)) under \(short(thread.id))") {
                    return diff
                }
            }
            // If replies were fully loaded (and not superseded by unannounced remote replies), the
            // full reply list must match truth in oldest-first order.
            if thread.didLoadReplies, !server.unannouncedReplyChange.contains(thread.id) {
                if actualReplyIDs != expectedReplies.map(\.id) {
                    return "replies under \(short(thread.id)) mismatch: sheet=\(actualReplyIDs.map(short)) truth=\(expectedReplies.map(\.id).map(short))"
                }
            }
        }
        return nil
    }

    private func compareComment(_ actual: SiteComment, _ expected: SiteComment, label: String) -> String? {
        if actual.isPending { return "\(label) still pending" }
        if actual.state != expected.state { return "\(label) state \(actual.state) != \(expected.state)" }
        if actual.body != expected.body { return "\(label) body \(actual.body.debugDescription) != \(expected.body.debugDescription)" }
        if actual.handle != expected.handle { return "\(label) handle \(String(describing: actual.handle)) != \(String(describing: expected.handle))" }
        if actual.mentions != expected.mentions { return "\(label) mentions \(actual.mentions) != \(expected.mentions)" }
        if actual.isOwn != expected.isOwn { return "\(label) isOwn \(actual.isOwn) != \(expected.isOwn)" }
        if actual.isLiked != expected.isLiked { return "\(label) isLiked \(actual.isLiked) != \(expected.isLiked)" }
        if actual.likeCount != expected.likeCount { return "\(label) likeCount \(actual.likeCount) != \(expected.likeCount)" }
        return nil
    }

    private func short(_ id: UUID) -> String { String(id.uuidString.suffix(4)) }

    private func describe(_ call: Call) -> String {
        switch call.kind {
        case .read: "read"
        case .replies(let parent, _): "replies(\(short(parent)))"
        case .one(let id): "one(\(short(id)))"
        case .post(let c, _, _, _, let mode): "post(\(short(c.id)), \(mode))"
        case .setLiked(let id, let liked, let fails): "like(\(short(id)), \(liked), fails:\(fails))"
        case .deleteWithinWindow(let id, let mode): "delWin(\(short(id)), \(mode))"
        case .deleteOutside(let id, let fails): "delOut(\(short(id)), fails:\(fails))"
        case .removeMyName(let id, _): "removeName(\(short(id)))"
        }
    }

    @Test func localAndNotifiedEventsConvergeWithoutRefresh() async {
        var failures: [String] = []
        for seed in UInt64(1)...250 {
            if let failure = await run(seed: seed, steps: 45, allowUnannouncedRemote: false) {
                failures.append(failure)
                if failures.count >= 3 { break }
            }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n\n"))")
    }

    @Test func localAndRemoteChangesWithDelayedAnswersConverge() async {
        var failures: [String] = []
        for seed in UInt64(1001)...1250 {
            if let failure = await run(seed: seed, steps: 45, allowUnannouncedRemote: true) {
                failures.append(failure)
                if failures.count >= 3 { break }
            }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n\n"))")
    }

    @Test func sharedReplyOutsideFirstPageConverges() async {
        var failures: [String] = []
        for seed in UInt64(2001)...2250 {
            if let failure = await runSharedReplyOutsideFirstPage(seed: seed) {
                failures.append(failure)
                if failures.count >= 3 { break }
            }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n\n"))")
    }
}

/// `nonisolated` adapter forwarding `SiteCommentsClient` calls to the `@MainActor` fake server.
private nonisolated struct SiteCommentsConvergenceClient: SiteCommentsClient {
    let server: SiteCommentsConvergencePropertyTests.Server

    func makeID() -> UUID { UUID() }

    func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        try await server.enqueueRead(cursor: cursor).get()
    }

    func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
        try await server.enqueueReplies(parent: parent, cursor: cursor).get()
    }

    func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await server.enqueuePost(comment, parent: parent, replyTo: replyTo, mentioning: nil).get()
    }

    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await server.enqueuePost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning).get()
    }

    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, as account: String?
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await server.enqueuePost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning).get()
    }

    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) {
        let answer = try await server.enqueueSetLiked(liked, comment: comment).get()
        return (answer.isLiked, answer.count)
    }

    func delete(_ comment: UUID) async throws(SiteCommentsActionError) {
        try await server.enqueueDeleteOutside(comment).get()
    }

    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome {
        await server.enqueueDeleteWithinWindow(comment)
    }

    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date, as account: String?) async -> SiteCommentDeleteOutcome {
        await server.enqueueDeleteWithinWindow(comment)
    }

    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {}

    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
        try await server.enqueueOne(comment).get().value
    }

    func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
        try await server.enqueueRemoveMyName(comment, account: SiteCommentsConvergencePropertyTests.me).get()
    }

    func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError) {
        try await server.enqueueRemoveMyName(comment, account: account ?? SiteCommentsConvergencePropertyTests.me).get()
    }
}
#endif
