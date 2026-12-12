#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import Messages
import Testing

/// Site Comments convergence under random interleavings: a fake server matches production
/// (`SiteCommentsFeed` + `server/internal/comments/read.go`) — paginating top-level comments and
/// replies with cursors, filtering blocked authors after pagination while keeping the cursor,
/// returning nil from `/one` for non-visible roots or blocked rows, and keeping deleted roots
/// with surviving replies as placeholders in page reads. After random interleavings settle, the
/// sheet's rows equal a window read of the server truth with the same loaded cursors, and ids
/// are unique.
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
        case notDeletedOffline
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
            case post(SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, account: String?, mode: PostMode)
            case setLiked(UUID, Bool, account: String?, fails: Bool)
            case deleteWithinWindow(UUID, account: String?, mode: DeleteMode)
            case deleteOutside(UUID, account: String?, fails: Bool)
            case removeMyName(UUID, account: String?)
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
        /// Current viewer account id; nil when signed out (Codex round 53, item 1).
        var viewerID: String? = SiteCommentsConvergencePropertyTests.me
        var blockedByAccount: [String: Set<String>] = [:]
        var likedByAccount: [String: Set<UUID>] = [:]
        var blocked: Set<String> {
            get { viewerID.map { blockedByAccount[$0] ?? [] } ?? [] }
            set { if let viewerID { blockedByAccount[viewerID] = newValue } }
        }
        var likedByMe: Set<UUID> {
            get { viewerID.map { likedByAccount[$0] ?? [] } ?? [] }
            set { if let viewerID { likedByAccount[viewerID] = newValue } }
        }
        var viewerAccount: SiteCommentsAccount {
            guard let viewerID, let handle = SiteCommentsConvergencePropertyTests.handles[viewerID] else { return .signedOut }
            return .signedIn(handle: handle, hasConversations: true)
        }
        var commentsDeleting: Set<UUID> = []
        var pendingDeletes: [PendingDelete] = []
        /// Refusal events emitted by `MessagesEngine` alongside `.notDeleted` so both delivery
        /// orders race with held window re-reads (Codex round 51, item 4).
        var pendingRefusalEvents: [UUID] = []
        var calls: [Call] = []
        /// Small page sizes match production pagination + viewer-filtered empty pages.
        var pageSize: Int? = 3
        var replyPageSize: Int? = 3
        /// Transient offline read failures to exercise backoff retry on window re-reads (c52 item 1).
        var offlineReadsRemaining = 0
        var nextPostMode: PostMode = .succeeds
        var nextDeleteMode: DeleteMode = .deleted
        var nextLikeFails = false
        var outsideDeleteFails: [UUID: Bool] = [:]
        var nextCreated = Date(timeIntervalSince1970: 1_800_000_000)
        var unannouncedChange = false

        func stamp() -> Date {
            nextCreated = nextCreated.addingTimeInterval(1)
            return nextCreated
        }

        func friends() -> [Friend] {
            guard let viewerID else { return [] }
            if viewerID == SiteCommentsConvergencePropertyTests.me {
                return [
                    Friend(
                        id: SiteCommentsConvergencePropertyTests.robin, handle: "robin", name: "Robin García",
                        conversationID: "dm-robin", isBlocked: blocked.contains(SiteCommentsConvergencePropertyTests.robin)
                    ),
                    Friend(
                        id: SiteCommentsConvergencePropertyTests.leo, handle: "leo", name: "Leo Brandt",
                        conversationID: "dm-leo", isBlocked: blocked.contains(SiteCommentsConvergencePropertyTests.leo)
                    ),
                ]
            }
            return [
                Friend(
                    id: SiteCommentsConvergencePropertyTests.robin, handle: "robin", name: "Robin García",
                    conversationID: "dm-robin", isBlocked: blocked.contains(SiteCommentsConvergencePropertyTests.robin)
                ),
                Friend(
                    id: SiteCommentsConvergencePropertyTests.me, handle: "me", name: "Me",
                    conversationID: "dm-me", isBlocked: blocked.contains(SiteCommentsConvergencePropertyTests.me)
                ),
            ]
        }

        func isHidden(_ comment: SiteComment) -> Bool {
            comment.state != .deleted && (comment.authorID.map { blocked.contains($0.lowercased()) } ?? false)
        }

        func forViewer(_ comment: SiteComment) -> SiteComment {
            var copy = comment
            if let viewerID {
                copy.isOwn = copy.state != .deleted && copy.authorID?.lowercased() == viewerID
                copy.isLiked = copy.state == .visible && likedByMe.contains(copy.id)
            } else {
                copy.isOwn = false
                copy.isLiked = false
            }
            return copy
        }

        /// Production pagination (`SiteCommentsFeed.swift`): slice raw rows first, keep `next`,
        /// then filter blocked authors for the viewer so a page may be empty with a next cursor.
        func pageSlice(of all: [SiteComment], cursor: String?, size: Int?) -> SiteCommentsPage {
            if let size {
                let start = cursor.flatMap(Int.init) ?? 0
                let raw = start < all.count ? Array(all[start..<min(start + size, all.count)]) : []
                let next = start + size < all.count ? String(start + size) : nil
                return SiteCommentsPage(
                    comments: raw.filter { !isHidden($0) }.map(forViewer),
                    next: next, isReadOnly: false, mentionsOn: true
                )
            }
            return SiteCommentsPage(
                comments: all.filter { !isHidden($0) }.map(forViewer),
                next: nil, isReadOnly: false, mentionsOn: true
            )
        }

        /// Window read of `all` from cursor `nil` up to `loadedCursor` (nil means exhausted).
        func windowSlice(of all: [SiteComment], loadedCursor: String?, size: Int?) -> [SiteComment] {
            guard let size else { return all.filter { !isHidden($0) }.map(forViewer) }
            let end = min(loadedCursor.flatMap(Int.init) ?? all.count, all.count)
            return Array(all.prefix(end)).filter { !isHidden($0) }.map(forViewer)
        }

        /// Production `/one` semantics (`server/internal/comments/read.go` + `SiteCommentsFeed`):
        /// returns nil for non-visible roots (including deleted roots with replies) and hides
        /// blocked comments or replies under blocked parents.
        func freshOne(_ id: UUID) -> (comment: SiteComment, parent: SiteComment?)? {
            if let root = roots.first(where: { $0.id == id }) {
                guard root.state == .visible, !isHidden(root) else { return nil }
                return (forViewer(root), nil)
            }
            for (parentID, list) in replies {
                if let reply = list.first(where: { $0.id == id }), let parent = roots.first(where: { $0.id == parentID }) {
                    guard reply.state == .visible, !isHidden(reply), !isHidden(parent) else { return nil }
                    return (forViewer(reply), forViewer(parent))
                }
            }
            return nil
        }

        // MARK: Server mutations (matching server rules in docs/research/comment-mentions-design.md)

        func applyPost(
            _ comment: SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, account: String?
        ) -> Result<SiteComment, SiteCommentsPostFailure> {
            guard let viewerID else { return .failure(.changed(.signedOut)) }
            if let account, account.lowercased() != viewerID { return .failure(.changed(.signedOut)) }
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
            if stored.authorID == nil { stored.authorID = viewerID }
            let author = stored.authorID?.lowercased()
            let friendIDs = Set(friends().filter { !$0.isBlocked }.map(\.id))
            // Keep only eligible (unblocked friend) mentions.
            if let mentioning {
                stored.mentions = mentioning.mentions.compactMap { out in
                    let target = out.accountID.lowercased()
                    guard target != author, !blocked.contains(target), friendIDs.contains(target) else { return nil }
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
            for key in likedByAccount.keys { likedByAccount[key]?.remove(id) }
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

        /// Block by the current viewer: permanently deletes mentions between viewer and `account`
        /// (§1.2) and adds `account` to the viewer's `blocked` set.
        func applyBlock(_ account: String) {
            guard let blocker = viewerID else { return }
            let account = account.lowercased()
            blockedByAccount[blocker, default: []].insert(account)
            func strip(_ comment: inout SiteComment) {
                let author = comment.authorID?.lowercased()
                if author == blocker { comment.mentions.removeAll { $0.accountID.lowercased() == account } }
                if author == account { comment.mentions.removeAll { $0.accountID.lowercased() == blocker } }
            }
            for i in roots.indices { strip(&roots[i]) }
            for parentID in Array(replies.keys) {
                var list = replies[parentID] ?? []
                for i in list.indices { strip(&list[i]) }
                replies[parentID] = list
            }
        }

        func applyUnblock(_ account: String) {
            guard let blocker = viewerID else { return }
            blockedByAccount[blocker, default: []].remove(account.lowercased())
        }

        func applySetLiked(_ liked: Bool, comment id: UUID, by account: String?) -> Result<LikeAnswer, SiteCommentsActionError> {
            guard let viewerID, let account, account.lowercased() == viewerID else {
                return .failure(.changed(.signedOut))
            }
            if let index = roots.firstIndex(where: { $0.id == id }) {
                guard roots[index].state == .visible else { return .failure(.changed(.gone)) }
                if liked {
                    if likedByAccount[viewerID, default: []].insert(id).inserted { roots[index].likeCount += 1 }
                } else if likedByAccount[viewerID, default: []].remove(id) != nil {
                    roots[index].likeCount = max(0, roots[index].likeCount - 1)
                }
                return .success(LikeAnswer(isLiked: liked, count: roots[index].likeCount))
            }
            for (parentID, var list) in replies {
                if let index = list.firstIndex(where: { $0.id == id }) {
                    guard list[index].state == .visible else { return .failure(.changed(.gone)) }
                    if liked {
                        if likedByAccount[viewerID, default: []].insert(id).inserted { list[index].likeCount += 1 }
                    } else if likedByAccount[viewerID, default: []].remove(id) != nil {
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
            } else {
                roots.insert(comment, at: 0)
            }
            unannouncedChange = true
        }

        // MARK: Enqueueing client calls

        func enqueueRead(cursor: String?) async -> Result<SiteCommentsPage, SiteCommentsReadError> {
            let call = Call(.read(cursor: cursor))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverRead = { done.resume(returning: $0) } }
        }

        func enqueueReplies(parent: UUID, cursor: String?) async -> Result<SiteCommentsPage, SiteCommentsActionError> {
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
            _ comment: SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, account: String? = nil
        ) async -> Result<SiteComment, SiteCommentsPostFailure> {
            let mode = nextPostMode
            nextPostMode = .succeeds
            let call = Call(.post(comment, parent: parent, replyTo: replyTo, mentioning: mentioning, account: account ?? viewerID, mode: mode))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverPost = { done.resume(returning: $0) } }
        }

        func enqueueSetLiked(_ liked: Bool, comment id: UUID) async -> Result<LikeAnswer, SiteCommentsActionError> {
            let fails = nextLikeFails
            nextLikeFails = false
            let call = Call(.setLiked(id, liked, account: viewerID, fails: fails))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverLike = { done.resume(returning: $0) } }
        }

        func enqueueDeleteWithinWindow(_ id: UUID, account: String? = nil) async -> SiteCommentDeleteOutcome {
            let mode = nextDeleteMode
            nextDeleteMode = .deleted
            let call = Call(.deleteWithinWindow(id, account: account ?? viewerID, mode: mode))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverDeleteWindow = { done.resume(returning: $0) } }
        }

        func enqueueDeleteOutside(_ id: UUID) async -> Result<Void, SiteCommentsActionError> {
            let fails = outsideDeleteFails.removeValue(forKey: id) ?? false
            let call = Call(.deleteOutside(id, account: viewerID, fails: fails))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverDeleteOutside = { done.resume(returning: $0) } }
        }

        func enqueueRemoveMyName(_ id: UUID, account: String?) async -> Result<Void, SiteCommentsActionError> {
            let call = Call(.removeMyName(id, account: account ?? viewerID))
            calls.append(call)
            return await withCheckedContinuation { done in call.deliverRemoveName = { done.resume(returning: $0) } }
        }

        func hasPendingCallFor(_ candidate: String?) -> Bool {
            guard let candidate else { return false }
            return calls.contains { call in
                switch call.kind {
                case .post(_, _, _, _, let account, _), .setLiked(_, _, let account, _),
                     .deleteWithinWindow(_, let account, _), .deleteOutside(_, let account, _),
                     .removeMyName(_, let account):
                    account?.lowercased() == candidate
                case .read, .replies, .one:
                    false
                }
            }
        }

        // MARK: Processing and delivering held calls

        func process(_ call: Call) {
            switch call.kind {
            case .read(let cursor):
                if offlineReadsRemaining > 0 {
                    offlineReadsRemaining -= 1
                    call.processed = Result<SiteCommentsPage, SiteCommentsReadError>.failure(.failed(.offline))
                } else {
                    call.processed = Result<SiteCommentsPage, SiteCommentsReadError>.success(
                        pageSlice(of: roots, cursor: cursor, size: pageSize)
                    )
                }
            case .replies(let parent, let cursor):
                if offlineReadsRemaining > 0 {
                    offlineReadsRemaining -= 1
                    call.processed = Result<SiteCommentsPage, SiteCommentsActionError>.failure(.offline)
                } else if roots.contains(where: { $0.id == parent }) {
                    call.processed = Result<SiteCommentsPage, SiteCommentsActionError>.success(
                        pageSlice(of: replies[parent] ?? [], cursor: cursor, size: replyPageSize)
                    )
                } else {
                    call.processed = Result<SiteCommentsPage, SiteCommentsActionError>.failure(.changed(.gone))
                }
            case .one(let id):
                if offlineReadsRemaining > 0 {
                    offlineReadsRemaining -= 1
                    call.processed = Result<OneAnswer, SiteCommentsReadError>.failure(.failed(.offline))
                } else {
                    call.processed = Result<OneAnswer, SiteCommentsReadError>.success(OneAnswer(value: freshOne(id)))
                }
            case .post(let comment, let parent, let replyTo, let mentioning, let account, let mode):
                if let account, account.lowercased() != viewerID {
                    call.processed = Result<SiteComment, SiteCommentsPostFailure>.failure(.changed(.signedOut))
                } else {
                    switch mode {
                    case .succeeds:
                        call.processed = applyPost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning, account: account)
                    case .failsNotStored:
                        call.processed = Result<SiteComment, SiteCommentsPostFailure>.failure(.offline)
                    case .failsAfterStored:
                        _ = applyPost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning, account: account)
                        call.processed = Result<SiteComment, SiteCommentsPostFailure>.failure(.offline)
                    }
                }
            case .setLiked(let id, let liked, let account, let fails):
                if fails {
                    call.processed = Result<LikeAnswer, SiteCommentsActionError>.failure(.offline)
                } else {
                    call.processed = applySetLiked(liked, comment: id, by: account)
                }
            case .deleteWithinWindow(let id, let account, let mode):
                if let account, account.lowercased() != viewerID {
                    call.processed = SiteCommentDeleteOutcome.notDeleted(.changed(.signedOut))
                } else {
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
                        pendingRefusalEvents.append(id)
                        call.processed = SiteCommentDeleteOutcome.notDeleted(.server)
                    case .notDeletedOffline:
                        pendingRefusalEvents.append(id)
                        offlineReadsRemaining = max(offlineReadsRemaining, 2)
                        call.processed = SiteCommentDeleteOutcome.notDeleted(.offline)
                    case .outsideWindowSucceeds:
                        outsideDeleteFails[id] = false
                        call.processed = SiteCommentDeleteOutcome.outsideWindow
                    case .outsideWindowFails:
                        outsideDeleteFails[id] = true
                        call.processed = SiteCommentDeleteOutcome.outsideWindow
                    }
                }
            case .deleteOutside(let id, let account, let fails):
                if let account, account.lowercased() != viewerID {
                    call.processed = Result<Void, SiteCommentsActionError>.failure(.changed(.signedOut))
                } else if fails {
                    call.processed = Result<Void, SiteCommentsActionError>.failure(.server)
                } else {
                    applyDelete(id)
                    call.processed = Result<Void, SiteCommentsActionError>.success(())
                }
            case .removeMyName(let id, let account):
                if let account, account.lowercased() != viewerID {
                    call.processed = Result<Void, SiteCommentsActionError>.failure(.changed(.signedOut))
                } else if let targetAccount = account ?? viewerID {
                    applyRemoveName(from: id, account: targetAccount)
                    call.processed = Result<Void, SiteCommentsActionError>.success(())
                } else {
                    call.processed = Result<Void, SiteCommentsActionError>.failure(.changed(.signedOut))
                }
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

    /// Seeds 5 top-level roots (spanning 2 pages at `pageSize = 3`) and 4 replies on `root1`
    /// (spanning 2 reply pages at `replyPageSize = 3`), including blocked-filterable authors.
    private func seedServer(_ server: Server) {
        let robinM = SiteCommentMention(accountID: Self.robin, handle: "robin", start: 6, length: 6, name: "Robin García")
        let leoM = SiteCommentMention(accountID: Self.leo, handle: "leo", start: 17, length: 4, name: "Leo Brandt")
        let meM0 = SiteCommentMention(accountID: Self.me, handle: "me", start: 0, length: 3, name: "Me")
        let root1 = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "hello @robin and @leo", created: server.stamp(),
            replyCount: 4, mentions: [robinM, leoM]
        )
        let reply1 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "@me reply 1", created: server.stamp(),
            mentions: [meM0]
        )
        let reply2 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "robin reply 2", created: server.stamp()
        )
        let reply3 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "robin reply 3", created: server.stamp()
        )
        let reply4 = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "reply @robin", created: server.stamp(),
            mentions: [SiteCommentMention(accountID: Self.robin, handle: "robin", start: 6, length: 6, name: "Robin García")]
        )
        let root2 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "@me from robin", created: server.stamp(),
            replyCount: 1, mentions: [meM0]
        )
        let r2Reply1 = SiteComment(
            authorID: Self.ana, handle: "ana", isOwn: false, body: "@me hey", created: server.stamp(),
            mentions: [meM0]
        )
        let root3 = SiteComment(
            authorID: Self.ana, handle: "ana", isOwn: false, body: "@me and @robin", created: server.stamp(),
            mentions: [meM0, SiteCommentMention(accountID: Self.robin, handle: "robin", start: 8, length: 6, name: "Robin García")]
        )
        let root4 = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "robin on page 2", created: server.stamp()
        )
        let root5 = SiteComment(
            authorID: Self.leo, handle: "leo", isOwn: false, body: "@me from leo p2", created: server.stamp(),
            mentions: [meM0]
        )
        server.roots = [root1, root2, root3, root4, root5]
        server.replies = [root1.id: [reply1, reply2, reply3, reply4], root2.id: [r2Reply1]]
    }

    private func run(seed: UInt64, steps: Int, allowUnannouncedRemote: Bool) async -> String? {
        var random = Random(state: seed)
        let server = Server()
        seedServer(server)
        let client = SiteCommentsConvergenceClient(server: server)
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "me", hasConversations: true), client: client,
            tintHold: .zero
        )
        model.restoreRetry = .zero
        model.mentionFriends = { server.friends() }
        model.ownAccountID = { server.viewerID }
        model.isDeleting = { server.commentsDeleting.contains($0) }
        model.isBlocked = { server.blocked.contains($0.lowercased()) }
        model.onBlock = { comment in
            if let author = comment.authorID { server.applyBlock(author) }
            return true
        }
        let field = model.field
        var log: [String] = []
        var postNumber = 0
        // Track own posts confirmed in this sheet and parents that were expanded/loaded so the
        // oracle allows only what the binding design keeps beyond the loaded cursor (tier 1, ea8127d8d).
        var sheetTopPosts: Set<UUID> = []
        var sheetReplies: [UUID: Set<UUID>] = [:]
        var loadedParents: Set<UUID> = []
        var postedReplyParents: Set<UUID> = []

        func deliverCall(_ call: Call) {
            if case .post(_, let parent, _, _, let account, _) = call.kind,
               let result = call.processed as? Result<SiteComment, SiteCommentsPostFailure>,
               case .success(let stored) = result,
               account?.lowercased() == server.viewerID?.lowercased()
            {
                if let parent { sheetReplies[parent, default: []].insert(stored.id) }
                else { sheetTopPosts.insert(stored.id) }
            }
            server.deliver(call)
        }

        func yieldTurns() async { for _ in 0..<20 { await Task.yield() } }

        func drainCalls(randomly: Bool) async -> Bool {
            for _ in 0..<600 {
                await yieldTurns()
                if server.calls.isEmpty, model.isIdleForTesting { return true }
                guard !server.calls.isEmpty else { continue }
                let call = randomly ? server.calls[random.below(server.calls.count)] : server.calls[0]
                if call.processed == nil { server.process(call) }
                deliverCall(call)
            }
            return server.calls.isEmpty && model.isIdleForTesting
        }

        // Initial load and expand the first thread so paginated replies participate from the start.
        let initialLoad = Task { await model.load() }
        guard await drainCalls(randomly: false) else { model.close(); return "seed \(seed): initial load never settled" }
        await initialLoad.value
        if let first = model.threads.first {
            loadedParents.insert(first.id)
            model.toggleReplies(of: first.id)
            guard await drainCalls(randomly: false) else { model.close(); return "seed \(seed): initial replies never settled" }
        }

        func allLoaded() -> [SiteComment] {
            model.threads.flatMap { [$0.root] + $0.replies }
        }

        for _ in 0..<steps {
            let roll = random.below(100)
            switch roll {
            case ..<11:
                // Local Post, or an unchanged Try Again retry after a failed Post (including lost
                // responses where the server stored the comment; Codex round 51, item 3).
                guard server.viewerID != nil, model.phase == .thread, !model.isPosting else { continue }
                if model.postFailure != nil, model.canPost, random.chance(70) {
                    let postModeRoll = random.below(100)
                    server.nextPostMode = postModeRoll < 60 ? .succeeds : (postModeRoll < 80 ? .failsNotStored : .failsAfterStored)
                    log.append("retryPost(\(server.nextPostMode))")
                    if let targetThread = model.replyTarget?.thread { postedReplyParents.insert(targetThread) }
                    model.post()
                    break
                }
                model.cancelReply()
                let visibleRoots = model.threads.map(\.root).filter { $0.state == .visible && !$0.isPending && $0.handle != nil }
                if !visibleRoots.isEmpty, random.chance(45) {
                    let chosen = visibleRoots[random.below(visibleRoots.count)]
                    model.reply(to: chosen)
                    postedReplyParents.insert(chosen.id)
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

            case ..<20:
                // Local Delete of an own loaded comment (including offline refusals and roots with
                // surviving replies; c52 items 1 and 3).
                guard server.viewerID != nil, model.phase == .thread else { continue }
                let own = allLoaded().filter { model.canDelete($0) }
                guard !own.isEmpty else { continue }
                let target = own[random.below(own.count)]
                let modes: [DeleteMode] = [
                    .deleted, .pendingConfirm, .pendingRefuse, .notDeleted, .notDeletedOffline,
                    .outsideWindowSucceeds, .outsideWindowFails,
                ]
                let mode = modes[random.below(modes.count)]
                server.nextDeleteMode = mode
                log.append("delete \(short(target.id)) \(mode)")
                if let parentThread = model.threads.first(where: { $0.replies.contains { $0.id == target.id } }),
                   !loadedParents.contains(parentThread.id), parentThread.replies.count <= 1
                {
                    postedReplyParents.remove(parentThread.id)
                }
                model.delete(target)

            case ..<27:
                // Settle one pending Delete or deliver a queued refusal event (both orders with
                // direct `.notDeleted` and held window re-reads; Codex round 51, item 4).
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

            case ..<32:
                // Clear History and Data discarding pending Deletes (Codex round 53, item 3).
                let cancelled = Array(server.commentsDeleting.union(server.pendingDeletes.map(\.id)))
                guard !cancelled.isEmpty else { continue }
                server.commentsDeleting = []
                server.pendingDeletes = []
                log.append("clearHistory(\(cancelled.count))")
                model.deletingChanged([])
                model.deletesCancelled(cancelled)

            case ..<38:
                // Sign out or switch accounts while reads or writes may be held (Codex round 53, item 1).
                let choices: [String?] = [nil, Self.me, Self.leo].filter {
                    $0 != server.viewerID && !server.hasPendingCallFor($0)
                }
                guard !choices.isEmpty else { continue }
                let nextViewer = choices[random.below(choices.count)]
                server.viewerID = nextViewer
                server.commentsDeleting = []
                server.pendingDeletes = []
                server.pendingRefusalEvents = []
                log.append("account(\(nextViewer.flatMap { Self.handles[$0] } ?? "signedOut"))")
                (sheetTopPosts, sheetReplies, loadedParents, postedReplyParents) = ([], [:], [], [])
                model.deletingChanged([])
                model.accountChanged(server.viewerAccount)

            case ..<44:
                // Remove My Name (sheet or Passport; Passport may arrive during `.loading`).
                guard let viewer = server.viewerID else { continue }
                if model.phase == .thread, random.chance(50) {
                    let mentioningMe = allLoaded().filter { model.canRemoveMyName($0) }
                    guard !mentioningMe.isEmpty else { continue }
                    let target = mentioningMe[random.below(mentioningMe.count)]
                    log.append("removeMyName \(short(target.id))")
                    model.removeMyName(from: target)
                } else {
                    let allServer = (server.roots + server.replies.values.flatMap { $0 }).filter {
                        $0.state == .visible && $0.mentions.contains { $0.accountID.lowercased() == viewer }
                    }
                    guard !allServer.isEmpty else { continue }
                    let target = allServer[random.below(allServer.count)]
                    server.applyRemoveName(from: target.id, account: viewer)
                    log.append("nameRemoved \(short(target.id))")
                    model.nameRemoved(from: target.id, account: viewer)
                }

            case ..<50:
                // Like or unlike a loaded comment.
                guard server.viewerID != nil, model.phase == .thread else { continue }
                let likeable = allLoaded().filter { model.showsHeart($0) }
                guard !likeable.isEmpty else { continue }
                let target = likeable[random.below(likeable.count)]
                server.nextLikeFails = random.chance(20)
                log.append("toggleLike \(short(target.id))")
                model.toggleLike(target)

            case ..<58:
                // Block or unblock a friend (from the sheet or from outside, racing held page reads;
                // Codex round 52, item 4).
                guard server.viewerID != nil else { continue }
                let friendIDs = server.friends().map(\.id)
                guard !friendIDs.isEmpty else { continue }
                let friendID = friendIDs[random.below(friendIDs.count)]
                if !server.blocked.contains(friendID) {
                    let hiddenRoots = Set(server.roots.filter { $0.state != .deleted && $0.authorID?.lowercased() == friendID }.map(\.id))
                    loadedParents.subtract(hiddenRoots)
                    postedReplyParents.subtract(hiddenRoots)
                    let byFriend = model.phase == .thread
                        ? allLoaded().filter { $0.state == .visible && !$0.isPending && $0.authorID?.lowercased() == friendID }
                        : []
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

            case ..<64:
                // Remote delete of own comment (another sheet, including during `.loading`; c52 item 2)
                // or unannounced remote post/delete by others.
                if let viewer = server.viewerID, random.chance(45) {
                    let own = (server.roots + server.replies.values.flatMap { $0 }).filter {
                        $0.state == .visible && $0.authorID?.lowercased() == viewer && !server.commentsDeleting.contains($0.id)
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
                            $0.state == .visible && $0.authorID?.lowercased() != server.viewerID
                        }
                        guard !others.isEmpty else { continue }
                        let target = others[random.below(others.count)]
                        server.applyDelete(target.id)
                        server.unannouncedChange = true
                        log.append("remoteDelete \(short(target.id))")
                    }
                }

            case ..<73:
                // Paging: loadMore (top-level page 2+), toggleReplies, moreReplies, or full reload.
                guard model.phase == .thread else { continue }
                let pageRoll = random.below(100)
                if pageRoll < 35, model.hasMore {
                    log.append("loadMore")
                    model.loadMore()
                } else if pageRoll < 65 {
                    let withMore = model.threads.filter { $0.didLoadReplies && $0.hasMoreReplies }
                    if !withMore.isEmpty {
                        let target = withMore[random.below(withMore.count)]
                        log.append("moreReplies \(short(target.id))")
                        loadedParents.insert(target.id)
                        model.moreReplies(of: target.id)
                    } else if let collapsed = model.threads.first(where: { !$0.isExpanded }) {
                        log.append("toggleReplies \(short(collapsed.id))")
                        loadedParents.insert(collapsed.id)
                        model.toggleReplies(of: collapsed.id)
                    }
                } else if pageRoll < 85, !model.threads.isEmpty {
                    let thread = model.threads[random.below(model.threads.count)]
                    if !thread.isExpanded {
                        log.append("toggleReplies \(short(thread.id))")
                        loadedParents.insert(thread.id)
                        model.toggleReplies(of: thread.id)
                    }
                } else if server.offlineReadsRemaining == 0 {
                    log.append("load")
                    (sheetTopPosts, sheetReplies, loadedParents, postedReplyParents) = ([], [:], [], [])
                    Task { await model.load() }
                }

            default:
                // Process or deliver one held call in random order.
                guard !server.calls.isEmpty else { continue }
                let call = server.calls[random.below(server.calls.count)]
                if call.processed == nil {
                    server.process(call)
                    log.append("process \(describe(call))")
                    if random.chance(35) {
                        deliverCall(call)
                        log.append("  deliver")
                    }
                } else {
                    deliverCall(call)
                    log.append("deliver \(describe(call))")
                }
            }
            await yieldTurns()
        }

        // Settle phase: reconnect offline reads and finish all pending Deletes (while earlier
        // calls may still be held).
        server.offlineReadsRemaining = 0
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

        // If unannounced remote mutations happened, start a fresh load WHILE earlier delayed
        // answers are still held so the new load races them rather than masking bugs after settle.
        if allowUnannouncedRemote, server.unannouncedChange {
            server.unannouncedChange = false
            log.append("settle overlapping load")
            (sheetTopPosts, sheetReplies, loadedParents, postedReplyParents) = ([], [:], [], [])
            Task { await model.load() }
            await yieldTurns()
        }

        // Release all held calls, refusal events, and newly spawned window re-reads in random
        // order until completely idle.
        for _ in 0..<2_000 {
            await yieldTurns()
            if !server.pendingRefusalEvents.isEmpty, server.calls.isEmpty || random.chance(35) {
                let id = server.pendingRefusalEvents.remove(at: random.below(server.pendingRefusalEvents.count))
                log.append("settle refusalEvent \(short(id))")
                model.deleteRefused(id)
                continue
            }
            if server.calls.isEmpty {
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
                if model.isIdleForTesting { break }
                continue
            }
            let call = server.calls[random.below(server.calls.count)]
            if call.processed == nil {
                server.offlineReadsRemaining = 0
                server.process(call)
            }
            deliverCall(call)
            log.append("settle \(describe(call))")
        }
        await yieldTurns()
        defer { model.close() }
        guard server.calls.isEmpty, server.pendingDeletes.isEmpty, server.pendingRefusalEvents.isEmpty, model.isIdleForTesting else {
            return "seed \(seed): never settled (calls:\(server.calls.count), pendingDeletes:\(server.pendingDeletes.count), refusals:\(server.pendingRefusalEvents.count), idle:\(model.isIdleForTesting))\nsteps: \(log.joined(separator: "; "))"
        }

        // Invariant: after settling, the sheet equals a window read of truth with the same loaded
        // cursors plus only locally kept own posts allowed by the design, and all ids are unique.
        if let mismatch = compare(
            model: model, server: server, sheetTopPosts: sheetTopPosts, sheetReplies: sheetReplies,
            eligibleSnapshotParents: loadedParents.union(postedReplyParents)
        ) {
            return "seed \(seed): \(mismatch)\nsteps: \(log.joined(separator: "; "))"
        }
        return nil
    }

    /// Seeded run for a shared reply whose parent is outside page 1, racing a held `/one(reply)`
    /// against Passport name removals on parent, reply, or both (c52 item 6), parent deletion,
    /// likes, blocks/unblocks, and top-level/reply paging.
    private func runSharedReplyOutsideFirstPage(seed: UInt64) async -> String? {
        var random = Random(state: seed)
        let server = Server()
        server.pageSize = 2
        server.replyPageSize = 3
        seedServer(server)
        let meM0 = SiteCommentMention(accountID: Self.me, handle: "me", start: 0, length: 3, name: "Me")
        let deleteParentScenario = random.chance(25)
        let rootOutside = SiteComment(
            authorID: deleteParentScenario ? Self.me : Self.ana,
            handle: deleteParentScenario ? "me" : "ana",
            isOwn: deleteParentScenario,
            body: deleteParentScenario ? "my page 2 parent" : "@me on page 2",
            created: server.stamp(),
            replyCount: 2,
            mentions: deleteParentScenario ? [] : [meM0]
        )
        let replyOutside = SiteComment(
            authorID: Self.leo, handle: "leo", isOwn: false, body: "@me shared reply",
            created: server.stamp(), mentions: [meM0]
        )
        let replySibling = SiteComment(
            authorID: Self.robin, handle: "robin", isOwn: false, body: "robin reply", created: server.stamp()
        )
        server.roots.append(rootOutside)
        server.replies[rootOutside.id] = [replyOutside, replySibling]

        let client = SiteCommentsConvergenceClient(server: server)
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "me", hasConversations: true), client: client,
            openAt: replyOutside.id, tintHold: .zero
        )
        model.restoreRetry = .zero
        model.mentionFriends = { server.friends() }
        model.ownAccountID = { server.viewerID }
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
        // Deliver the first top-level page (which excludes `rootOutside`).
        for _ in 0..<40 {
            await yieldTurns()
            if let readCall = server.calls.first(where: { if case .read = $0.kind { true } else { false } }) {
                server.process(readCall)
                server.deliver(readCall)
                log.append("page1")
                break
            }
        }
        // Wait for `open(at: replyOutside.id)` to issue `/one(replyOutside)` and snapshot stale rows.
        var heldReplyOne: Call?
        for _ in 0..<40 {
            await yieldTurns()
            if let oneCall = server.calls.first(where: { if case .one(let id) = $0.kind { id == replyOutside.id } else { false } }) {
                server.process(oneCall)
                heldReplyOne = oneCall
                log.append("hold one(replyOutside)")
                break
            }
        }
        guard let heldReplyOne else { model.close(); return "seed \(seed): open(at:) never asked for one(replyOutside)" }

        // While `/one(replyOutside)` is held, mutate `rootOutside` and/or `replyOutside` externally
        // (Passport removal on parent, reply, or both — c52 item 6 — or another sheet's delete).
        if deleteParentScenario {
            server.applyDelete(rootOutside.id)
            log.append("deleteConfirmed(rootOutside)")
            model.deleteConfirmed(rootOutside.id)
        } else {
            let which = random.below(3)
            if which == 0 || which == 2 {
                server.applyRemoveName(from: rootOutside.id, account: Self.me)
                log.append("nameRemoved(rootOutside)")
                model.nameRemoved(from: rootOutside.id, account: Self.me)
            }
            if which == 1 || which == 2 {
                await yieldTurns()
                server.applyRemoveName(from: replyOutside.id, account: Self.me)
                log.append("nameRemoved(replyOutside)")
                model.nameRemoved(from: replyOutside.id, account: Self.me)
            }
        }
        await yieldTurns()
        if random.chance(60) {
            for _ in 0..<20 {
                await yieldTurns()
                let otherCalls = server.calls.filter { $0 !== heldReplyOne }
                guard let call = otherCalls.first else { break }
                if call.processed == nil { server.process(call) }
                server.deliver(call)
                log.append("early \(describe(call))")
            }
        }

        // Mix random actions (likes, robin blocks/unblocks, loadMore, moreReplies, call deliveries
        // including releasing `heldReplyOne`) before settling.
        for _ in 0..<30 {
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
            case ..<52:
                if let target = model.threads.first(where: { $0.id == rootOutside.id && $0.earlierReplies > 0 }) {
                    log.append("moreReplies \(short(target.id))")
                    model.moreReplies(of: target.id)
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

        for _ in 0..<800 {
            await yieldTurns()
            if server.calls.isEmpty, model.isIdleForTesting { break }
            guard !server.calls.isEmpty else { continue }
            let call = server.calls[random.below(server.calls.count)]
            if call.processed == nil { server.process(call) }
            server.deliver(call)
            log.append("settle \(describe(call))")
        }
        await initialLoad.value
        await yieldTurns()
        defer { model.close() }
        guard server.calls.isEmpty, model.isIdleForTesting else {
            return "seed \(seed): never settled (calls:\(server.calls.count), idle:\(model.isIdleForTesting))\nsteps: \(log.joined(separator: "; "))"
        }

        // Verify unique ids, window-read equality with pinned card target `rootOutside`/`replyOutside`,
        // and updated mentions/placeholder/replies.
        guard model.phase == .thread else { return "seed \(seed): phase \(model.phase)" }
        let windowRoots = server.windowSlice(of: server.roots, loadedCursor: model.loadedTopCursorForTesting, size: server.pageSize)
        var expectedRoots = windowRoots
        if let one = server.freshOne(replyOutside.id), let parent = one.parent, !expectedRoots.contains(where: { $0.id == parent.id }) {
            expectedRoots.insert(parent, at: 0)
        }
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
            let expectedReplies = server.windowSlice(
                of: server.replies[thread.id] ?? [], loadedCursor: thread.cursor, size: server.replyPageSize
            )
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
            if thread.didLoadReplies, thread.replies.map(\.id) != expectedReplies.map(\.id) {
                return "seed \(seed): loaded replies mismatch under \(short(thread.id))\nsteps: \(log.joined(separator: "; "))"
            }
        }
        if Set(model.threads.map(\.id)) != Set(expectedRoots.map(\.id)) {
            return "seed \(seed): window roots mismatch: sheet=\(model.threads.map(\.id).map(short)) expected=\(expectedRoots.map(\.id).map(short))\nsteps: \(log.joined(separator: "; "))"
        }
        guard let placed = model.threads.first(where: { $0.id == rootOutside.id }) else {
            return "seed \(seed): opened parent rootOutside missing\nsteps: \(log.joined(separator: "; "))"
        }
        if !placed.replies.contains(where: { $0.id == replyOutside.id }) {
            return "seed \(seed): opened replyOutside missing under rootOutside\nsteps: \(log.joined(separator: "; "))"
        }
        return nil
    }

    /// Oracle: compares the settled sheet against a window read of server truth using the sheet's
    /// exact loaded top-level and reply cursors, allowing only locally kept own posts beyond the
    /// loaded cursor (and snapshot parents that were already showing replies) as required by the
    /// binding design (tier 1, ea8127d8d).
    private func compare(
        model: SiteCommentsModel, server: Server,
        sheetTopPosts: Set<UUID>, sheetReplies: [UUID: Set<UUID>], eligibleSnapshotParents: Set<UUID>
    ) -> String? {
        guard model.phase == .thread else { return "phase is \(model.phase), expected .thread" }
        let topCursor = model.loadedTopCursorForTesting
        if model.hasMore != (topCursor != nil) {
            return "hasMore (\(model.hasMore)) disagrees with topCursor (\(String(describing: topCursor)))"
        }
        let expectedRoots = server.windowSlice(of: server.roots, loadedCursor: topCursor, size: server.pageSize)
        let expectedRootIDs = Set(expectedRoots.map(\.id))
        let allVisibleRootsByID = Dictionary(
            uniqueKeysWithValues: server.roots.filter { !server.isHidden($0) }.map { ($0.id, server.forViewer($0)) }
        )
        let actualRootIDs = model.threads.map(\.id)
        var allIDs: Set<UUID> = []
        for thread in model.threads {
            if !allIDs.insert(thread.id).inserted { return "duplicate id across threads: \(short(thread.id))" }
            for reply in thread.replies {
                if !allIDs.insert(reply.id).inserted { return "duplicate id across threads: \(short(reply.id))" }
            }
        }
        var leading = 0
        if topCursor != nil {
            while leading < model.threads.count {
                let thread = model.threads[leading]
                guard sheetTopPosts.contains(thread.id), !expectedRootIDs.contains(thread.id),
                      let expected = allVisibleRootsByID[thread.id] else { break }
                if let diff = compareComment(thread.root, expected, label: "kept root \(short(thread.id))") { return diff }
                if thread.didLoadReplies || !thread.replies.isEmpty {
                    return "kept top-level own post \(short(thread.id)) has unexpected replies"
                }
                leading += 1
            }
        }
        var trailing = model.threads.count
        if topCursor != nil {
            while trailing > leading {
                let thread = model.threads[trailing - 1]
                guard eligibleSnapshotParents.contains(thread.id), !expectedRootIDs.contains(thread.id),
                      allVisibleRootsByID[thread.id] != nil,
                      !thread.didLoadReplies, thread.isExpanded, !thread.replies.isEmpty,
                      let allowedReplies = sheetReplies[thread.id], !allowedReplies.isEmpty else { break }
                let serverRepliesByID = Dictionary(
                    uniqueKeysWithValues: (server.replies[thread.id] ?? []).filter { !server.isHidden($0) }.map { ($0.id, server.forViewer($0)) }
                )
                guard thread.replies.allSatisfy({ allowedReplies.contains($0.id) && serverRepliesByID[$0.id] != nil }) else { break }
                if thread.root.isPending { return "snapshot root \(short(thread.id)) still pending" }
                for reply in thread.replies {
                    if let diff = compareComment(reply, serverRepliesByID[reply.id]!, label: "snapshot reply \(short(reply.id)) under \(short(thread.id))") {
                        return diff
                    }
                }
                trailing -= 1
            }
        }
        let windowThreads = Array(model.threads[leading..<trailing])
        if windowThreads.map(\.id) != expectedRoots.map(\.id) {
            return "window roots mismatch (cursor=\(String(describing: topCursor))): sheet=\(actualRootIDs.map(short)) truth=\(expectedRoots.map(\.id).map(short))"
        }
        for (thread, expected) in zip(windowThreads, expectedRoots) {
            if let diff = compareComment(thread.root, expected, label: "root \(short(thread.id))") { return diff }
            if thread.didLoadReplies {
                if thread.hasMoreReplies != (thread.cursor != nil) {
                    return "thread \(short(thread.id)) hasMoreReplies (\(thread.hasMoreReplies)) disagrees with cursor (\(String(describing: thread.cursor)))"
                }
                let expectedReplies = server.windowSlice(
                    of: server.replies[thread.id] ?? [], loadedCursor: thread.cursor, size: server.replyPageSize
                )
                let expectedReplyIDs = Set(expectedReplies.map(\.id))
                let prefixCount = min(thread.replies.count, expectedReplies.count)
                let extraReplies = Array(thread.replies.dropFirst(expectedReplies.count))
                let allowedExtra = (thread.isExpanded && thread.cursor != nil) ? (sheetReplies[thread.id] ?? []) : []
                let serverRepliesByID = Dictionary(
                    uniqueKeysWithValues: (server.replies[thread.id] ?? []).filter { !server.isHidden($0) }.map { ($0.id, server.forViewer($0)) }
                )
                let extraValid = extraReplies.allSatisfy {
                    allowedExtra.contains($0.id) && !expectedReplyIDs.contains($0.id) && serverRepliesByID[$0.id] != nil
                }
                if thread.replies.prefix(prefixCount).map(\.id) != expectedReplies.map(\.id) || !extraValid {
                    return "replies under \(short(thread.id)) mismatch (cursor=\(String(describing: thread.cursor))): sheet=\(thread.replies.map(\.id).map(short)) truth=\(expectedReplies.map(\.id).map(short))"
                }
                for (reply, expectedReply) in zip(thread.replies, expectedReplies) {
                    if let diff = compareComment(reply, expectedReply, label: "reply \(short(reply.id)) under \(short(thread.id))") {
                        return diff
                    }
                }
                for reply in extraReplies {
                    if let diff = compareComment(reply, serverRepliesByID[reply.id]!, label: "kept reply \(short(reply.id)) under \(short(thread.id))") {
                        return diff
                    }
                }
            } else if !thread.replies.isEmpty {
                return "unloaded thread \(short(thread.id)) has stray replies \(thread.replies.map(\.id).map(short))"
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
        if actual.replyCount != expected.replyCount { return "\(label) replyCount \(actual.replyCount) != \(expected.replyCount)" }
        return nil
    }

    private func short(_ id: UUID) -> String { String(id.uuidString.suffix(4)) }

    private func describe(_ call: Call) -> String {
        switch call.kind {
        case .read(let cursor): "read(\(cursor ?? "nil"))"
        case .replies(let parent, let cursor): "replies(\(short(parent)), \(cursor ?? "nil"))"
        case .one(let id): "one(\(short(id)))"
        case .post(let c, _, _, _, _, let mode): "post(\(short(c.id)), \(mode))"
        case .setLiked(let id, let liked, _, let fails): "like(\(short(id)), \(liked), fails:\(fails))"
        case .deleteWithinWindow(let id, _, let mode): "delWin(\(short(id)), \(mode))"
        case .deleteOutside(let id, _, let fails): "delOut(\(short(id)), fails:\(fails))"
        case .removeMyName(let id, _): "removeName(\(short(id)))"
        }
    }

    /// Fixed regression seeds from tier 1 on ea8127d8d (stray replies in unloaded threads and an
    /// unexpanded parent resurrected as a snapshot root).
    @Test func ea8127d8dRegressionSeedsConverge() async {
        let localOnlySeeds: [UInt64] = [34, 66, 210]
        let remoteSeeds: [UInt64] = [1145, 1193]
        var failures: [String] = []
        for seed in localOnlySeeds {
            if let failure = await run(seed: seed, steps: 45, allowUnannouncedRemote: false) {
                failures.append(failure)
            }
        }
        for seed in remoteSeeds {
            if let failure = await run(seed: seed, steps: 45, allowUnannouncedRemote: true) {
                failures.append(failure)
            }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n\n"))")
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
        try await server.enqueuePost(comment, parent: parent, replyTo: replyTo, mentioning: mentioning, account: account).get()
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
        await server.enqueueDeleteWithinWindow(comment, account: account)
    }

    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {}

    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
        try await server.enqueueOne(comment).get().value
    }

    func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
        try await server.enqueueRemoveMyName(comment, account: nil).get()
    }

    func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError) {
        try await server.enqueueRemoveMyName(comment, account: account).get()
    }
}
#endif
