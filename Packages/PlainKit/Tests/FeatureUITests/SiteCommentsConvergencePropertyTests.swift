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
        var commentsDeleting: Set<UUID> = []
        var pendingDeletes: [PendingDelete] = []
        var calls: [Call] = []
        var nextPostMode: PostMode = .succeeds
        var nextDeleteMode: DeleteMode = .deleted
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
            return copy
        }

        func freshRoots() -> [SiteComment] {
            roots.filter { !isHidden($0) }.map(forViewer)
        }

        func freshReplies(for parent: UUID) -> [SiteComment] {
            (replies[parent] ?? []).filter { !isHidden($0) }.map(forViewer)
        }

        func freshOne(_ id: UUID) -> (comment: SiteComment, parent: SiteComment?)? {
            if let root = roots.first(where: { $0.id == id }) {
                return isHidden(root) ? nil : (forViewer(root), nil)
            }
            for (parentID, list) in replies {
                if let reply = list.first(where: { $0.id == id }), let parent = roots.first(where: { $0.id == parentID }) {
                    guard !isHidden(reply), !isHidden(parent) else { return nil }
                    return (forViewer(reply), forViewer(parent))
                }
            }
            return nil
        }

        // MARK: Server mutations (matching server rules in docs/research/comment-mentions-design.md)

        func applyPost(_ comment: SiteComment, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?) -> Result<SiteComment, SiteCommentsPostFailure> {
            // Idempotent retry by comment id.
            if let existing = freshOne(comment.id) { return .success(existing.comment) }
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
            if let index = roots.firstIndex(where: { $0.id == id }) {
                let hasReplies = !(replies[id]?.isEmpty ?? true)
                if hasReplies {
                    roots[index].state = .deleted
                    roots[index].authorID = nil
                    roots[index].handle = nil
                    roots[index].body = ""
                    roots[index].isOwn = false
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
            let account = account.lowercased()
            blocked.remove(account)
            if roots.contains(where: { $0.authorID?.lowercased() == account }) { unannouncedRootChange = true }
            for (parentID, list) in replies where list.contains(where: { $0.authorID?.lowercased() == account }) {
                unannouncedReplyChange.insert(parentID)
            }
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
            case .read:
                call.processed = Result<SiteCommentsPage, SiteCommentsReadError>.success(
                    SiteCommentsPage(comments: freshRoots(), next: nil, isReadOnly: false, mentionsOn: true)
                )
            case .replies(let parent, _):
                if roots.contains(where: { $0.id == parent && !isHidden($0) }) {
                    call.processed = Result<SiteCommentsPage, SiteCommentsActionError>.success(
                        SiteCommentsPage(comments: freshReplies(for: parent), next: nil, isReadOnly: false, mentionsOn: true)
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
                // Local Post (root or reply, with or without a mention of an unblocked friend).
                guard !model.isPosting else { continue }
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
                server.nextPostMode = postModeRoll < 70 ? .succeeds : (postModeRoll < 85 ? .failsNotStored : .failsAfterStored)
                log.append("post(\(server.nextPostMode))")
                model.post()

            case ..<26:
                // Local Delete of an own loaded comment.
                let own = allLoaded().filter { model.canDelete($0) }
                guard !own.isEmpty else { continue }
                let target = own[random.below(own.count)]
                let modes: [DeleteMode] = [.deleted, .pendingConfirm, .pendingRefuse, .notDeleted, .outsideWindowSucceeds, .outsideWindowFails]
                let mode = modes[random.below(modes.count)]
                server.nextDeleteMode = mode
                log.append("delete \(short(target.id)) \(mode)")
                model.delete(target)

            case ..<34:
                // Settle one pending Delete (possibly before `.pending` itself was delivered!).
                guard !server.pendingDeletes.isEmpty else { continue }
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

            case ..<42:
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

            case ..<52:
                // Block or unblock a friend (from the sheet or from outside).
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
                    let hasHiddenComments = server.roots.contains { $0.authorID?.lowercased() == friendID }
                        || server.replies.values.contains { $0.contains { $0.authorID?.lowercased() == friendID } }
                    if allowUnannouncedRemote || !hasHiddenComments {
                        server.applyUnblock(friendID)
                        log.append("unblock \(Self.handles[friendID]!)")
                        model.friendsChanged(blocksChanged: [friendID])
                    }
                }

            case ..<60:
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

            case ..<68:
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

        // If unannounced remote mutations (posts/deletes by others, or unblocks of hidden comments)
        // happened after the last page read, start a page read WHILE earlier delayed answers are
        // still held so the new read races them rather than masking bugs after settling.
        let expandedWithUnannounced = model.threads.contains { $0.didLoadReplies && server.unannouncedReplyChange.contains($0.id) }
        if allowUnannouncedRemote, server.unannouncedRootChange || expandedWithUnannounced {
            log.append("settle overlapping load")
            Task { await model.load() }
            await yieldTurns()
        }

        // Release all held calls and any newly spawned rereads in random order until completely idle.
        for _ in 0..<800 {
            await yieldTurns()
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
        guard server.calls.isEmpty, server.pendingDeletes.isEmpty else {
            return "seed \(seed): never settled (\(server.calls.count) calls, \(server.pendingDeletes.count) pending deletes)\nsteps: \(log.joined(separator: "; "))"
        }

        // Verify the sheet's rows equal a fresh read of the server truth.
        if let mismatch = compare(model: model, server: server) {
            return "seed \(seed): \(mismatch)\nsteps: \(log.joined(separator: "; "))"
        }
        return nil
    }

    private func compare(model: SiteCommentsModel, server: Server) -> String? {
        guard model.phase == .thread else { return "phase is \(model.phase), expected .thread" }
        let expectedRoots = server.freshRoots()
        let actualRootIDs = model.threads.map(\.id)
        if Set(actualRootIDs).count != actualRootIDs.count {
            return "duplicate root ids: \(actualRootIDs.map(short))"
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
        return nil
    }

    private func short(_ id: UUID) -> String { String(id.uuidString.suffix(4)) }

    private func describe(_ call: Call) -> String {
        switch call.kind {
        case .read: "read"
        case .replies(let parent, _): "replies(\(short(parent)))"
        case .one(let id): "one(\(short(id)))"
        case .post(let c, _, _, _, let mode): "post(\(short(c.id)), \(mode))"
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

    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) { (liked, 0) }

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
