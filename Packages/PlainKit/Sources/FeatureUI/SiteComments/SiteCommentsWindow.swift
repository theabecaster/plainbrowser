#if os(iOS)
import Foundation

/// Off-main-actor window fetch, assembly and diff for `SiteCommentsModel` (window re-read, lead
/// decision). Kept `nonisolated` so paging loops, filtering, deduplication and diffing stay off
/// the main thread under `FeatureUI`'s default MainActor isolation.
nonisolated enum SiteCommentsWindow {
    struct CardTarget: Equatable, Sendable {
        var id: UUID
        var marks: Bool
    }

    struct PendingPost: Sendable {
        var comment: SiteComment
        var parentID: UUID?
    }

    struct CardFound: Sendable {
        var comment: SiteComment
        var parent: SiteComment?
    }

    struct ReplyPlan: Sendable {
        var pages: Int
        var exhausted: Bool
        /// Follow reply cursors until this reply id appears or the list ends (Codex round 54, item 5).
        var untilID: UUID? = nil
    }

    struct Plan: Sendable {
        var host: String
        var topPages: Int
        var topExhausted: Bool
        var replyPlans: [UUID: ReplyPlan]
        var expandedIDs: Set<UUID>
        var cardTarget: CardTarget?
        var account: SiteCommentsAccount
        var ownAccountID: String?
        var blockedFriends: Set<String>
    }

    struct RawReplies: Sendable {
        var comments: [SiteComment]
        var pages: Int
        var next: String?
    }

    struct Raw: Sendable {
        var topComments: [SiteComment]
        var topPages: Int
        var topNext: String?
        var isReadOnly: Bool
        var mentionsOn: Bool
        var replies: [UUID: RawReplies]
        var cardFound: CardFound?
        var cardLookedUp: Bool
        var authorIDs: Set<String>
        var commentIDs: Set<UUID>
        var lastTopPageIDs: Set<UUID>
        var exhaustedEmptyBudget: Bool
    }

    enum FetchResult: Sendable {
        case fetched(Raw)
        case off(SiteCommentsOff)
        case offReadNeeded
        case failed(SiteCommentsLoadFailure)
    }

    enum CardOutcome: Sendable {
        case none
        case found(UUID)
        case pendingDelete(UUID)
        case gone
    }

    struct Built: Sendable {
        var threads: [SiteCommentThread]
        var changed: Bool
        var topPages: Int
        var topNext: String?
        var isReadOnly: Bool
        var mentionsOn: Bool
        var replyPages: [UUID: Int]
        var hiddenByDelete: Set<UUID>
        var forceExpanded: Set<UUID>
        var cardOutcome: CardOutcome
        var cardTargetPinned: Bool
        var presentIDs: Set<UUID>
        var lastTopPageHadVisible: Bool
        var exhaustedEmptyBudget: Bool
    }

    struct PageContext: Sendable {
        var blocked: Set<String>
        var deleting: Set<UUID>
        var pendingPost: PendingPost?
        var account: SiteCommentsAccount
        var ownID: String?
    }

    struct PageResult: Sendable {
        var addedVisible: Bool
        var hiddenByDelete: Set<UUID>
        var presentIDs: Set<UUID>
        var pinnedResolved: Bool
    }

    /// Reads the loaded top-level pages, every expanded reply list through its loaded cursor, and
    /// the card navigation target (if outside the loaded pages) off the main actor.
    static func fetch(_ plan: Plan, client: any SiteCommentsClient) async -> FetchResult {
        var topComments: [SiteComment] = []
        var topPages = 0
        var cursor: String?
        var lastTop: SiteCommentsPage?
        var seenTop: Set<UUID> = []
        var lastTopPageIDs: Set<UUID> = []
        var lastPageHadVisible = false
        var emptyLeft = 5
        let maxTop = plan.topExhausted ? max(plan.topPages + 10, 50) : plan.topPages + 6
        while topPages < maxTop {
            if Task.isCancelled { return .failed(.server) }
            let page: SiteCommentsPage
            do throws(SiteCommentsReadError) {
                page = try await client.read(host: plan.host, cursor: cursor)
            } catch {
                switch error {
                case .off(let off): return .off(off)
                case .failed(let failure): return .failed(failure)
                }
            }
            topComments.append(contentsOf: page.comments)
            var pageNewIDs: Set<UUID> = []
            var pageHasVisible = false
            for comment in page.comments where seenTop.insert(comment.id).inserted {
                pageNewIDs.insert(comment.id)
                if !isHidden(comment, plan.blockedFriends) { pageHasVisible = true }
            }
            lastTopPageIDs = pageNewIDs
            lastPageHadVisible = pageHasVisible
            lastTop = page
            topPages += 1
            guard let next = page.next, next != cursor else { break }
            if plan.topExhausted {
                cursor = next
                continue
            }
            if topPages >= plan.topPages {
                // Judge visibility on the newly requested page so paging does not stall behind a
                // blocked page after a nonempty earlier page (Codex round 53, item 5).
                if !pageHasVisible, emptyLeft > 0 {
                    emptyLeft -= 1
                    cursor = next
                    continue
                }
                break
            }
            cursor = next
        }
        guard let lastTop else { return .failed(.server) }
        let exhaustedEmptyBudget = !lastPageHadVisible && lastTop.next != nil && (emptyLeft == 0 || topPages >= maxTop)

        var replies: [UUID: RawReplies] = [:]
        var goneParents: Set<UUID> = []
        var fetchedParents: Set<UUID> = []
        for comment in topComments where plan.replyPlans[comment.id] != nil && fetchedParents.insert(comment.id).inserted {
            guard let rPlan = plan.replyPlans[comment.id] else { continue }
            switch await fetchReplies(of: comment.id, host: plan.host, plan: rPlan, blocked: plan.blockedFriends, client: client) {
            case .success(let rawReplies): replies[comment.id] = rawReplies
            case .failure(.changed(.off)): return .offReadNeeded
            case .failure(.changed(.gone)): goneParents.insert(comment.id)
            case .failure(let error): return .failed(error == .offline ? .offline : .server)
            }
        }
        if !goneParents.isEmpty { topComments.removeAll { goneParents.contains($0.id) } }

        var cardFound: CardFound?
        var cardLookedUp = false
        if let target = plan.cardTarget {
            let inTop = topComments.contains { $0.id == target.id }
            let inReplies = !inTop && replies.values.contains { $0.comments.contains { $0.id == target.id } }
            if !inTop, !inReplies {
                cardLookedUp = true
                do throws(SiteCommentsReadError) {
                    if let found = try await client.one(target.id, host: plan.host) {
                        cardFound = CardFound(comment: found.comment, parent: found.parent)
                    }
                } catch {
                    switch error {
                    case .off(let off): return .off(off)
                    case .failed(let failure): return .failed(failure)
                    }
                }
                let pinnedRoot = cardFound?.parent?.id ?? cardFound?.comment.id
                if let rootID = pinnedRoot, !fetchedParents.contains(rootID), let rPlan = plan.replyPlans[rootID] {
                    switch await fetchReplies(of: rootID, host: plan.host, plan: rPlan, blocked: plan.blockedFriends, client: client) {
                    case .success(let rawReplies): replies[rootID] = rawReplies
                    case .failure(.changed(.off)): return .offReadNeeded
                    case .failure(.changed(.gone)): cardFound = nil
                    case .failure(let error): return .failed(error == .offline ? .offline : .server)
                    }
                }
            }
        }

        var authorIDs: Set<String> = []
        var commentIDs: Set<UUID> = []
        func record(_ comment: SiteComment) {
            commentIDs.insert(comment.id)
            if comment.state != .deleted, let author = comment.authorID?.lowercased() { authorIDs.insert(author) }
        }
        for comment in topComments { record(comment) }
        for rawReplies in replies.values { for reply in rawReplies.comments { record(reply) } }
        if let cardFound {
            record(cardFound.comment)
            if let parent = cardFound.parent { record(parent) }
        }
        return .fetched(Raw(
            topComments: topComments, topPages: topPages, topNext: lastTop.next,
            isReadOnly: lastTop.isReadOnly, mentionsOn: lastTop.mentionsOn,
            replies: replies, cardFound: cardFound, cardLookedUp: cardLookedUp,
            authorIDs: authorIDs, commentIDs: commentIDs,
            lastTopPageIDs: lastTopPageIDs, exhaustedEmptyBudget: exhaustedEmptyBudget
        ))
    }

    static func fetchTopPage(
        host: String, cursor: String?, client: any SiteCommentsClient
    ) async -> Result<SiteCommentsPage, SiteCommentsReadError> {
        do throws(SiteCommentsReadError) { return .success(try await client.read(host: host, cursor: cursor)) }
        catch { return .failure(error) }
    }

    static func fetchReplies(
        of parent: UUID, host: String, from startCursor: String? = nil, plan: ReplyPlan,
        blocked: Set<String>, client: any SiteCommentsClient
    ) async -> Result<RawReplies, SiteCommentsActionError> {
        var comments: [SiteComment] = []
        var pages = 0
        var cursor = startCursor
        var last: SiteCommentsPage?
        var seen: Set<UUID> = []
        var foundTarget = false
        var emptyLeft = 5
        let maxPages = (plan.exhausted || plan.untilID != nil) ? max(plan.pages + 10, 50) : plan.pages + 6
        while pages < maxPages {
            if Task.isCancelled { return .failure(.server) }
            let page: SiteCommentsPage
            do throws(SiteCommentsActionError) {
                page = try await client.replies(to: parent, host: host, cursor: cursor)
            } catch {
                return .failure(error)
            }
            comments.append(contentsOf: page.comments)
            var pageHasVisible = false
            for comment in page.comments where seen.insert(comment.id).inserted {
                if comment.id == plan.untilID { foundTarget = true }
                if !isHidden(comment, blocked) { pageHasVisible = true }
            }
            last = page
            pages += 1
            guard let next = page.next, next != cursor else { break }
            if plan.exhausted || (plan.untilID != nil && !foundTarget) {
                cursor = next
                continue
            }
            if pages >= plan.pages {
                // Judge visibility on the newly requested reply page so paging continues past
                // empty blocked pages while demand remains (Codex round 53, item 5).
                if !pageHasVisible, emptyLeft > 0 {
                    emptyLeft -= 1
                    cursor = next
                    continue
                }
                break
            }
            cursor = next
        }
        return .success(RawReplies(comments: comments, pages: pages, next: last?.next))
    }

    /// Assembles and diffs the sheet's threads off the main actor (window re-read, lead decision).
    static func build(
        raw: Raw, plan: Plan, blockedAuthors: Set<String>, pendingDeleteIDs: Set<UUID>,
        pendingPost: PendingPost?, previous: [SiteCommentThread]
    ) async -> Built {
        var seenIDs: Set<UUID> = []
        var hiddenByDelete: Set<UUID> = []
        var forceExpanded: Set<UUID> = []
        var threads: [SiteCommentThread] = []

        for comment in raw.topComments where !isHidden(comment, blockedAuthors) && seenIDs.insert(comment.id).inserted {
            let root: SiteComment
            if pendingDeleteIDs.contains(comment.id) {
                hiddenByDelete.insert(comment.id)
                guard comment.replyCount > 0 || pendingPost?.parentID == comment.id else { continue }
                root = deletedPlaceholder(from: comment)
            } else {
                root = ownComment(comment, account: plan.account, ownID: plan.ownAccountID)
            }
            var thread = SiteCommentThread(root: root)
            thread.isExpanded = plan.expandedIDs.contains(root.id)
            if let rawReplies = raw.replies[root.id] {
                applyReplies(
                    rawReplies, to: &thread, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete,
                    blockedAuthors: blockedAuthors, pendingDeleteIDs: pendingDeleteIDs,
                    account: plan.account, ownID: plan.ownAccountID
                )
            }
            threads.append(thread)
        }

        var cardOutcome: CardOutcome = .none
        var cardTargetPinned = false
        if let target = plan.cardTarget {
            if !raw.cardLookedUp {
                let rawComment = raw.topComments.first { $0.id == target.id }
                    ?? raw.replies.values.lazy.flatMap(\.comments).first { $0.id == target.id }
                if let rawComment {
                    if rawComment.state == .deleted || isHidden(rawComment, blockedAuthors) {
                        cardOutcome = .gone
                    } else if pendingDeleteIDs.contains(rawComment.id) {
                        hiddenByDelete.insert(rawComment.id)
                        cardOutcome = .pendingDelete(rawComment.id)
                    } else {
                        cardOutcome = .found(rawComment.id)
                    }
                } else {
                    cardOutcome = .gone
                }
            } else if let found = raw.cardFound, found.comment.state != .deleted,
                      !isHidden(found.comment, blockedAuthors), found.parent.map({ !isHidden($0, blockedAuthors) }) ?? true {
                if pendingDeleteIDs.contains(found.comment.id) {
                    hiddenByDelete.insert(found.comment.id)
                    cardOutcome = .pendingDelete(found.comment.id)
                } else {
                    cardOutcome = .found(found.comment.id)
                    cardTargetPinned = placeCard(
                        found, into: &threads, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete,
                        forceExpanded: &forceExpanded, pendingDeleteIDs: pendingDeleteIDs,
                        account: plan.account, ownID: plan.ownAccountID,
                        repliesByParent: raw.replies, blockedAuthors: blockedAuthors, expandedIDs: plan.expandedIDs
                    )
                }
            } else {
                cardOutcome = .gone
            }
        }

        if let pending = pendingPost, !pendingDeleteIDs.contains(pending.comment.id), !seenIDs.contains(pending.comment.id) {
            if let parentID = pending.parentID { forceExpanded.insert(parentID) }
            insertPending(pending, into: &threads, seenIDs: &seenIDs, account: plan.account, ownID: plan.ownAccountID)
        }

        let replyPages = raw.replies.mapValues(\.pages)
        let lastTopPageHadVisible = threads.contains { raw.lastTopPageIDs.contains($0.id) }
        return Built(
            threads: threads, changed: threads != previous, topPages: raw.topPages, topNext: raw.topNext,
            isReadOnly: raw.isReadOnly, mentionsOn: raw.mentionsOn, replyPages: replyPages,
            hiddenByDelete: hiddenByDelete, forceExpanded: forceExpanded, cardOutcome: cardOutcome,
            cardTargetPinned: cardTargetPinned, presentIDs: seenIDs,
            lastTopPageHadVisible: lastTopPageHadVisible, exhaustedEmptyBudget: raw.exhaustedEmptyBudget
        )
    }

    static func placeCard(
        _ found: CardFound, into threads: inout [SiteCommentThread], context: PageContext
    ) -> (pinned: Bool, hiddenByDelete: Set<UUID>) {
        var seen = Set(threads.flatMap { [$0.id] + $0.replies.map(\.id) })
        var (hidden, forceExpanded): (Set<UUID>, Set<UUID>) = ([], [])
        let pinned = placeCard(
            found, into: &threads, seenIDs: &seen, hiddenByDelete: &hidden, forceExpanded: &forceExpanded,
            pendingDeleteIDs: context.deleting, account: context.account, ownID: context.ownID,
            repliesByParent: [:], blockedAuthors: context.blocked, expandedIDs: []
        )
        return (pinned, hidden)
    }

    /// Preserves the sheet's current expand/collapse choices and any still-pending post when
    /// applying a freshly built window onto the main actor.
    static func finalizeWindow(
        _ built: Built, current: [SiteCommentThread], context: PageContext
    ) -> (threads: [SiteCommentThread], present: Set<UUID>) {
        let currentExpanded = Dictionary(current.map { ($0.id, $0.isExpanded) }, uniquingKeysWith: { first, _ in first })
        var updated = built.threads
        for i in updated.indices where !built.forceExpanded.contains(updated[i].id) {
            if let expanded = currentExpanded[updated[i].id] { updated[i].isExpanded = expanded }
        }
        var present = built.presentIDs
        if let pending = context.pendingPost, !context.deleting.contains(pending.comment.id), !present.contains(pending.comment.id) {
            insertPending(pending, into: &updated, seenIDs: &present, account: context.account, ownID: context.ownID)
        }
        return (updated, present)
    }

    @discardableResult
    static func placeCard(
        _ found: CardFound, into threads: inout [SiteCommentThread], seenIDs: inout Set<UUID>,
        hiddenByDelete: inout Set<UUID>, forceExpanded: inout Set<UUID>, pendingDeleteIDs: Set<UUID>,
        account: SiteCommentsAccount, ownID: String?, repliesByParent: [UUID: RawReplies],
        blockedAuthors: Set<String>, expandedIDs: Set<UUID>
    ) -> Bool {
        let comment = ownComment(found.comment, account: account, ownID: ownID)
        if let parent = found.parent {
            let parentRoot: SiteComment
            if pendingDeleteIDs.contains(parent.id) {
                hiddenByDelete.insert(parent.id)
                parentRoot = deletedPlaceholder(from: parent)
            } else {
                parentRoot = ownComment(parent, account: account, ownID: ownID)
            }
            if let index = threads.firstIndex(where: { $0.id == parent.id }) {
                var updated = parentRoot
                updated.replyCount += threads[index].replies.filter(\.isPending).count
                threads[index].root = updated
                var pinned = false
                if threads[index].didLoadReplies {
                    if !threads[index].replies.contains(where: { $0.id == comment.id }), seenIDs.insert(comment.id).inserted {
                        insertPinnedReply(comment, into: &threads[index].replies)
                        pinned = true
                    }
                } else if seenIDs.insert(comment.id).inserted {
                    let pending = threads[index].replies.filter { $0.isPending && $0.id != comment.id }
                    threads[index].replies = [comment] + pending
                    threads[index].earlierReplies = max(0, threads[index].root.replyCount - threads[index].replies.count)
                    pinned = true
                }
                threads[index].isExpanded = true
                forceExpanded.insert(parent.id)
                return pinned
            } else {
                seenIDs.insert(parent.id)
                var thread = SiteCommentThread(root: parentRoot)
                var pinned = false
                if let rawReplies = repliesByParent[parent.id] {
                    applyReplies(
                        rawReplies, to: &thread, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete,
                        blockedAuthors: blockedAuthors, pendingDeleteIDs: pendingDeleteIDs,
                        account: account, ownID: ownID
                    )
                    if !thread.replies.contains(where: { $0.id == comment.id }), seenIDs.insert(comment.id).inserted {
                        insertPinnedReply(comment, into: &thread.replies)
                        pinned = true
                    }
                } else {
                    seenIDs.insert(comment.id)
                    thread.replies = [comment]
                    thread.earlierReplies = max(0, thread.root.replyCount - 1)
                    pinned = true
                }
                thread.isExpanded = true
                forceExpanded.insert(parent.id)
                threads.insert(thread, at: 0)
                return pinned
            }
        } else if !threads.contains(where: { $0.id == comment.id }), seenIDs.insert(comment.id).inserted {
            var thread = SiteCommentThread(root: comment)
            if let rawReplies = repliesByParent[comment.id] {
                applyReplies(
                    rawReplies, to: &thread, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete,
                    blockedAuthors: blockedAuthors, pendingDeleteIDs: pendingDeleteIDs,
                    account: account, ownID: ownID
                )
            }
            thread.isExpanded = expandedIDs.contains(comment.id)
            threads.insert(thread, at: 0)
            return true
        }
        return false
    }

    private static func insertPinnedReply(_ comment: SiteComment, into replies: inout [SiteComment]) {
        let at = replies.firstIndex { $0.isPending || $0.created > comment.created } ?? replies.count
        replies.insert(comment, at: at)
    }

    static func insertPending(
        _ pending: PendingPost, into threads: inout [SiteCommentThread], seenIDs: inout Set<UUID>,
        account: SiteCommentsAccount, ownID: String?
    ) {
        let row = ownComment(pending.comment, account: account, ownID: ownID)
        if let parentID = pending.parentID, let index = threads.firstIndex(where: { $0.id == parentID }) {
            seenIDs.insert(row.id)
            threads[index].replies.append(row)
            threads[index].posted.insert(row.id)
            threads[index].root.replyCount += 1
            threads[index].isExpanded = true
        } else if pending.parentID == nil {
            seenIDs.insert(row.id)
            threads.insert(SiteCommentThread(root: row), at: 0)
        }
    }

    /// Applies fetched reply pages onto a thread in server order, merging any card-pinned reply
    /// into its server position and keeping an in-flight pending reply last (Codex round 54, item 3).
    static func applyReplies(
        _ rawReplies: RawReplies, to thread: inout SiteCommentThread, replacing: Bool,
        pinnedReply: SiteComment?, context: PageContext
    ) -> PageResult {
        var (seenIDs, hiddenByDelete): (Set<UUID>, Set<UUID>) = ([], [])
        return applyReplies(
            rawReplies, to: &thread, replacing: replacing, pinnedReply: pinnedReply,
            pendingPost: context.pendingPost, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete,
            blockedAuthors: context.blocked, pendingDeleteIDs: context.deleting,
            account: context.account, ownID: context.ownID
        )
    }

    @discardableResult
    private static func applyReplies(
        _ rawReplies: RawReplies, to thread: inout SiteCommentThread, replacing: Bool = true,
        pinnedReply: SiteComment? = nil, pendingPost: PendingPost? = nil,
        seenIDs: inout Set<UUID>, hiddenByDelete: inout Set<UUID>,
        blockedAuthors: Set<String>, pendingDeleteIDs: Set<UUID>,
        account: SiteCommentsAccount, ownID: String?
    ) -> PageResult {
        var list: [SiteComment] = []
        var omittedByDelete = 0
        if !replacing {
            for reply in thread.replies where !reply.isPending && reply.id != pinnedReply?.id && !isHidden(reply, blockedAuthors) && seenIDs.insert(reply.id).inserted {
                if pendingDeleteIDs.contains(reply.id) {
                    hiddenByDelete.insert(reply.id)
                    omittedByDelete += 1
                    continue
                }
                list.append(reply)
            }
        }
        let beforeIncoming = list.count
        for reply in rawReplies.comments where !isHidden(reply, blockedAuthors) && seenIDs.insert(reply.id).inserted {
            if pendingDeleteIDs.contains(reply.id) {
                hiddenByDelete.insert(reply.id)
                omittedByDelete += 1
                continue
            }
            list.append(ownComment(reply, account: account, ownID: ownID))
        }
        let addedVisible = list.count > beforeIncoming
        var pinnedResolved = false
        if let pinnedReply {
            if seenIDs.contains(pinnedReply.id) || rawReplies.next == nil {
                pinnedResolved = true
            } else if !isHidden(pinnedReply, blockedAuthors), !pendingDeleteIDs.contains(pinnedReply.id), seenIDs.insert(pinnedReply.id).inserted {
                insertPinnedReply(ownComment(pinnedReply, account: account, ownID: ownID), into: &list)
            }
        }
        var posted: Set<UUID> = []
        if let pending = pendingPost, pending.parentID == thread.id,
           !pendingDeleteIDs.contains(pending.comment.id), seenIDs.insert(pending.comment.id).inserted {
            let row = ownComment(pending.comment, account: account, ownID: ownID)
            list.append(row)
            posted.insert(row.id)
        }
        thread.replies = list
        thread.posted = posted
        thread.hasMoreReplies = rawReplies.next != nil
        thread.cursor = rawReplies.next
        thread.didLoadReplies = true
        thread.earlierReplies = 0
        if omittedByDelete > 0 {
            thread.root.replyCount = max(list.count, thread.root.replyCount - omittedByDelete)
        }
        return PageResult(addedVisible: addedVisible, hiddenByDelete: hiddenByDelete, presentIDs: seenIDs, pinnedResolved: pinnedResolved)
    }

    /// Applies a top-level page onto the sheet's threads, moving any card-pinned root into its
    /// server position once paging reaches it (Codex round 54, item 3).
    static func applyTopPage(
        _ page: SiteCommentsPage, to threads: inout [SiteCommentThread], replacing: Bool,
        pinnedRootID: UUID?, context: PageContext
    ) -> PageResult {
        var hiddenByDelete: Set<UUID> = []
        var pinnedThread: SiteCommentThread?
        var pinnedResolved = false
        if !replacing, let pinnedRootID,
           let idx = threads.firstIndex(where: { $0.id == pinnedRootID }),
           page.comments.contains(where: { $0.id == pinnedRootID && !isHidden($0, context.blocked) && !context.deleting.contains($0.id) }) {
            pinnedThread = threads.remove(at: idx)
            pinnedResolved = true
        }
        var seenIDs = replacing ? Set<UUID>() : Set(threads.map(\.id))
        var incoming: [SiteCommentThread] = []
        for comment in page.comments where !isHidden(comment, context.blocked) && seenIDs.insert(comment.id).inserted {
            if context.deleting.contains(comment.id) {
                hiddenByDelete.insert(comment.id)
                guard comment.replyCount > 0 || context.pendingPost?.parentID == comment.id else { continue }
                incoming.append(SiteCommentThread(root: deletedPlaceholder(from: comment)))
                continue
            }
            let own = ownComment(comment, account: context.account, ownID: context.ownID)
            if var pinned = pinnedThread, pinned.id == comment.id {
                pinned.root = own
                incoming.append(pinned)
            } else {
                incoming.append(SiteCommentThread(root: own))
            }
        }
        if replacing { threads = incoming } else { threads += incoming }
        if replacing, let pending = context.pendingPost, !context.deleting.contains(pending.comment.id), !seenIDs.contains(pending.comment.id) {
            insertPending(pending, into: &threads, seenIDs: &seenIDs, account: context.account, ownID: context.ownID)
        }
        return PageResult(
            addedVisible: !incoming.isEmpty, hiddenByDelete: hiddenByDelete,
            presentIDs: seenIDs, pinnedResolved: pinnedResolved
        )
    }

    static func isHidden(_ comment: SiteComment, _ blocked: Set<String>) -> Bool {
        comment.state != .deleted && (comment.authorID.map { blocked.contains($0.lowercased()) } ?? false)
    }

    /// Whether two `SiteCommentsAccount` values represent the same signed-in identity or state
    /// (ignoring non-identity fields like `hasConversations` or a ban rule; Codex round 53, item 1).
    static func sameAccountIdentity(_ lhs: SiteCommentsAccount, _ rhs: SiteCommentsAccount) -> Bool {
        switch (lhs, rhs) {
        case (.signedIn(let a, _), .signedIn(let b, _)): a.lowercased() == b.lowercased()
        case (.banned, .banned), (.settingUp, .settingUp), (.signedOut, .signedOut): true
        default: false
        }
    }

    static func ownComment(_ comment: SiteComment, account: SiteCommentsAccount, ownID: String?, clearLikes: Bool = false) -> SiteComment {
        var comment = comment
        if clearLikes { comment.isLiked = false }
        switch account {
        case .signedIn(let handle, _):
            if let own = ownID, let author = comment.authorID?.lowercased() {
                comment.isOwn = author == own
            } else if let authorHandle = comment.handle {
                comment.isOwn = authorHandle.lowercased() == handle.lowercased()
            }
        case .signedOut, .banned, .settingUp:
            comment.isOwn = false
            if account == .signedOut { comment.isLiked = false }
        }
        return comment
    }

    static func deletedPlaceholder(from comment: SiteComment) -> SiteComment {
        var placeholder = comment
        placeholder.state = .deleted
        placeholder.authorID = nil
        placeholder.handle = nil
        placeholder.body = ""
        placeholder.isOwn = false
        placeholder.isLiked = false
        placeholder.likeCount = 0
        placeholder.mentions = []
        return placeholder
    }
}
#endif
