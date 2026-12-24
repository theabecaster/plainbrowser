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

    /// A comment posted in this sheet (pending or confirmed) kept locally until a window read
    /// contains it or shows its parent gone (Codex round 55, items 1–3).
    struct OwnPost: Sendable {
        var comment: SiteComment
        var parent: SiteComment?
        var order: Int
        var parentID: UUID? { parent?.id }
    }

    /// Tracks a card-pinned root and reply separately so paging resolves each independently (Codex round 55, item 4).
    struct CardPin: Equatable, Sendable {
        var rootID: UUID?
        var replyID: UUID?
    }

    struct CardFound: Sendable {
        var comment: SiteComment
        var parent: SiteComment?
    }

    struct ReplyPlan: Sendable {
        var pages: Int
        var exhausted: Bool
    }

    struct Plan: Sendable {
        var host: String
        var topPages: Int
        var topExhausted: Bool
        var replyPlans: [UUID: ReplyPlan]
        var expandedIDs: Set<UUID>
        var allowedSnapshotParents: Set<UUID> = []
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
        var goneParents: Set<UUID>
        var authorIDs: Set<String>
        var commentIDs: Set<UUID>
        var lastTopPageIDs: Set<UUID>
        var exhaustedEmptyBudget: Bool
        /// The first page's word on the site's owner, and the hidden list's replies.
        var isClaimed = false
        var hiddenCount = 0
        var hiddenReplies: [UUID: [SiteComment]] = [:]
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
        /// The site's owner hid it, or the comment it answers.
        case hidden(UUID)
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
        var cardPin: CardPin
        var presentIDs: Set<UUID>
        var readIDs: Set<UUID>
        var readRootIDs: Set<UUID>
        var goneParents: Set<UUID>
        var snapshotParentIDs: Set<UUID>
        var lastTopPageHadVisible: Bool
        var exhaustedEmptyBudget: Bool
        var isClaimed = false
        var hiddenCount = 0

        /// True once this read already contains `post` or proves its parent gone (Codex round 55, items 1–3).
        func dropsOwnPost(_ post: OwnPost) -> Bool {
            readIDs.contains(post.comment.id)
                || post.parentID.map { goneParents.contains($0) || (topNext == nil && !readRootIDs.contains($0)) } == true
        }
    }

    struct PageContext: Sendable {
        var blocked: Set<String>
        var deleting: Set<UUID>
        var ownPosts: [OwnPost]
        var account: SiteCommentsAccount
        var ownID: String?
    }

    struct PageResult: Sendable {
        var addedVisible: Bool
        var hiddenByDelete: Set<UUID>
        var presentIDs: Set<UUID>
        var pinnedResolved: Bool
        var resolvedRoots: Set<UUID> = []
        var serverIDs: Set<UUID> = []
        var snapshotParents: Set<UUID> = []
    }

    /// Reads the loaded top-level pages, every expanded reply list through its loaded cursor, and
    /// the card navigation target (if outside the loaded pages) off the main actor.
    static func fetch(_ plan: Plan, client: any SiteCommentsClient) async -> FetchResult {
        var (topComments, topPages, cursor, lastTop) = ([SiteComment](), 0, Optional<String>.none, Optional<SiteCommentsPage>.none)
        var (seenTop, lastTopPageIDs, lastPageHadVisible, emptyLeft) = (Set<UUID>(), Set<UUID>(), false, 5)
        var (isClaimed, hiddenCount, hiddenReplies) = (false, 0, [UUID: [SiteComment]]())
        let targetTopPages = max(1, plan.topPages)
        let maxTop = plan.topExhausted ? max(targetTopPages + 10, 50) : targetTopPages + 6
        while topPages < maxTop {
            if Task.isCancelled { return .failed(.server) }
            let page: SiteCommentsPage
            do throws(SiteCommentsReadError) { page = try await client.read(host: plan.host, cursor: cursor) } catch {
                switch error {
                case .off(let off): return .off(off)
                case .failed(let failure): return .failed(failure)
                }
            }
            topComments.append(contentsOf: page.comments)
            if topPages == 0 { (isClaimed, hiddenCount) = (page.isClaimed, page.hiddenCount) }
            hiddenReplies.merge(page.hiddenReplies) { $0 + $1 }
            var (pageNewIDs, pageHasVisible) = (Set<UUID>(), false)
            for comment in page.comments where seenTop.insert(comment.id).inserted {
                pageNewIDs.insert(comment.id)
                if !isHidden(comment, plan.blockedFriends) { pageHasVisible = true }
            }
            (lastTopPageIDs, lastPageHadVisible, lastTop, topPages) = (pageNewIDs, pageHasVisible, page, topPages + 1)
            guard let next = page.next, next != cursor else { break }
            if plan.topExhausted { cursor = next; continue }
            if topPages >= targetTopPages {
                // Judge visibility on the newly requested page so paging does not stall behind a
                // blocked page after a nonempty earlier page (Codex round 53, item 5).
                if !pageHasVisible, emptyLeft > 0 { emptyLeft -= 1; cursor = next; continue }
                break
            }
            cursor = next
        }
        guard let lastTop else { return .failed(.server) }
        let exhaustedEmptyBudget = !lastPageHadVisible && lastTop.next != nil && (emptyLeft == 0 || topPages >= maxTop)

        var (replies, goneParents, fetchedParents) = ([UUID: RawReplies](), Set<UUID>(), Set<UUID>())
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

        var (cardFound, cardLookedUp) = (Optional<CardFound>.none, false)
        if let target = plan.cardTarget,
           !topComments.contains(where: { $0.id == target.id }),
           !replies.values.contains(where: { $0.comments.contains { $0.id == target.id } })
        {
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
            if let rootID = cardFound?.parent?.id ?? cardFound?.comment.id, !fetchedParents.contains(rootID), let rPlan = plan.replyPlans[rootID] {
                switch await fetchReplies(of: rootID, host: plan.host, plan: rPlan, blocked: plan.blockedFriends, client: client) {
                case .success(let rawReplies): replies[rootID] = rawReplies
                case .failure(.changed(.off)): return .offReadNeeded
                case .failure(.changed(.gone)): cardFound = nil; goneParents.insert(rootID)
                case .failure(let error): return .failed(error == .offline ? .offline : .server)
                }
            }
        }

        var (authorIDs, commentIDs) = (Set<String>(), Set<UUID>())
        let allComments = topComments + hiddenReplies.values.joined() + replies.values.flatMap(\.comments) + (cardFound.map { [$0.comment] + ($0.parent.map { [$0] } ?? []) } ?? [])
        for comment in allComments {
            commentIDs.insert(comment.id)
            if comment.state != .deleted, let author = comment.authorID?.lowercased() { authorIDs.insert(author) }
        }
        return .fetched(Raw(
            topComments: topComments, topPages: topPages, topNext: lastTop.next,
            isReadOnly: lastTop.isReadOnly, mentionsOn: lastTop.mentionsOn,
            replies: replies, cardFound: cardFound, cardLookedUp: cardLookedUp, goneParents: goneParents,
            authorIDs: authorIDs, commentIDs: commentIDs,
            lastTopPageIDs: lastTopPageIDs, exhaustedEmptyBudget: exhaustedEmptyBudget,
            isClaimed: isClaimed, hiddenCount: hiddenCount, hiddenReplies: hiddenReplies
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
        var (comments, pages, cursor, last) = ([SiteComment](), 0, startCursor, Optional<SiteCommentsPage>.none)
        var (seen, emptyLeft) = (Set<UUID>(), 5)
        let maxPages = plan.exhausted ? max(plan.pages + 10, 50) : plan.pages + 6
        while pages < maxPages {
            if Task.isCancelled { return .failure(.server) }
            let page: SiteCommentsPage
            do throws(SiteCommentsActionError) { page = try await client.replies(to: parent, host: host, cursor: cursor) }
            catch { return .failure(error) }
            comments.append(contentsOf: page.comments)
            var pageHasVisible = false
            for comment in page.comments where seen.insert(comment.id).inserted {
                if !isHidden(comment, blocked) { pageHasVisible = true }
            }
            (last, pages) = (page, pages + 1)
            guard let next = page.next, next != cursor else { break }
            if plan.exhausted { cursor = next; continue }
            if pages >= plan.pages {
                // Judge visibility on the newly requested reply page so paging continues past
                // empty blocked pages while demand remains (Codex round 53, item 5).
                if !pageHasVisible, emptyLeft > 0 { emptyLeft -= 1; cursor = next; continue }
                break
            }
            cursor = next
        }
        return .success(RawReplies(comments: comments, pages: pages, next: last?.next))
    }

    /// Assembles and diffs the sheet's threads off the main actor (window re-read, lead decision).
    static func build(
        raw: Raw, plan: Plan, context: PageContext, previous: [SiteCommentThread]
    ) async -> Built {
        var (seenIDs, hiddenByDelete, forceExpanded) = (Set<UUID>(), Set<UUID>(), Set<UUID>())
        var (readRootIDs, threads) = (Set(raw.topComments.map(\.id)), [SiteCommentThread]())

        for comment in raw.topComments where !isHidden(comment, context.blocked) && seenIDs.insert(comment.id).inserted {
            if context.deleting.contains(comment.id) {
                hiddenByDelete.insert(comment.id)
                guard comment.replyCount > 0 || context.ownPosts.contains(where: { $0.parentID == comment.id && !context.deleting.contains($0.comment.id) }) else { continue }
            }
            var thread = SiteCommentThread(root: rootRow(comment, context: context, hidden: &hiddenByDelete))
            thread.isExpanded = plan.expandedIDs.contains(thread.id)
            if let rawReplies = raw.replies[thread.id] {
                let res = applyReplies(rawReplies, to: &thread, context: context)
                seenIDs.formUnion(res.presentIDs); hiddenByDelete.formUnion(res.hiddenByDelete)
            }
            if let res = applyHiddenReplies(raw.hiddenReplies[thread.id], to: &thread, context: context) {
                seenIDs.formUnion(res.presentIDs); hiddenByDelete.formUnion(res.hiddenByDelete)
            }
            if thread.onlyHidden, thread.replies.isEmpty { continue }
            threads.append(thread)
        }

        var (cardOutcome, cardPin) = (CardOutcome.none, CardPin())
        if let target = plan.cardTarget {
            if !raw.cardLookedUp {
                let rawComment = raw.topComments.first { $0.id == target.id }
                    ?? raw.replies.values.lazy.flatMap(\.comments).first { $0.id == target.id }
                if let rawComment, rawComment.state != .deleted, !isHidden(rawComment, context.blocked) {
                    if context.deleting.contains(rawComment.id) { hiddenByDelete.insert(rawComment.id); cardOutcome = .pendingDelete(rawComment.id) }
                    else { cardOutcome = .found(rawComment.id) }
                } else { cardOutcome = .gone }
            } else if let found = raw.cardFound, found.comment.state != .deleted,
                      !isHidden(found.comment, context.blocked), found.parent.map({ !isHidden($0, context.blocked) }) ?? true {
                readRootIDs.insert(found.parent?.id ?? found.comment.id)
                if context.deleting.contains(found.comment.id) {
                    hiddenByDelete.insert(found.comment.id); cardOutcome = .pendingDelete(found.comment.id)
                } else if found.comment.isHidden || found.parent?.isHidden == true {
                    cardOutcome = .hidden(found.comment.id)
                } else {
                    cardOutcome = .found(found.comment.id)
                    let placed = placeCard(found, into: &threads, repliesByParent: raw.replies, expandedIDs: plan.expandedIDs, context: context)
                    cardPin = placed.pin
                    seenIDs.formUnion(placed.seenIDs); hiddenByDelete.formUnion(placed.hiddenByDelete); forceExpanded.formUnion(placed.forceExpanded)
                }
            } else { cardOutcome = .gone }
        }

        let readIDs = seenIDs.union(hiddenByDelete)
        var snapshotParentIDs: Set<UUID> = []
        insertOwnPosts(
            into: &threads, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete, forceExpanded: &forceExpanded,
            snapshotParentIDs: &snapshotParentIDs, goneParents: raw.goneParents, topExhausted: raw.topNext == nil,
            readRootIDs: readRootIDs, cardPin: cardPin, allowedSnapshotParents: plan.allowedSnapshotParents, context: context
        )
        return Built(
            threads: threads, changed: threads != previous, topPages: raw.topPages, topNext: raw.topNext,
            isReadOnly: raw.isReadOnly, mentionsOn: raw.mentionsOn, replyPages: raw.replies.mapValues(\.pages),
            hiddenByDelete: hiddenByDelete, forceExpanded: forceExpanded, cardOutcome: cardOutcome,
            cardPin: cardPin, presentIDs: seenIDs, readIDs: readIDs, readRootIDs: readRootIDs,
            goneParents: raw.goneParents, snapshotParentIDs: snapshotParentIDs,
            lastTopPageHadVisible: threads.contains { raw.lastTopPageIDs.contains($0.id) },
            exhaustedEmptyBudget: raw.exhaustedEmptyBudget, isClaimed: raw.isClaimed, hiddenCount: raw.hiddenCount
        )
    }

    /// The hidden list: a comment that is not hidden, over the replies to it that are. They are
    /// all it shows (the rest are in the thread), open from the start. Nil: none.
    private static func applyHiddenReplies(
        _ hidden: [SiteComment]?, to thread: inout SiteCommentThread, context: PageContext
    ) -> PageResult? {
        guard let hidden else { return nil }
        var raw = RawReplies(comments: thread.onlyHidden ? thread.replies : [], pages: 1, next: nil)
        raw.comments = (raw.comments + hidden).sorted { $0.created < $1.created }
        let result = applyReplies(raw, to: &thread, context: context)
        (thread.onlyHidden, thread.isExpanded) = (true, true)
        thread.root.replyCount = thread.replies.count
        return result
    }

    /// Preserves the sheet's current expand/collapse choices and any local own posts when applying
    /// a freshly built window onto the main actor.
    static func finalizeWindow(
        _ built: Built, current: [SiteCommentThread], currentSnapshotParents: Set<UUID> = [], context: PageContext
    ) -> (threads: [SiteCommentThread], present: Set<UUID>, snapshotParents: Set<UUID>) {
        let currentExpanded = Dictionary(current.map { ($0.id, $0.isExpanded) }, uniquingKeysWith: { first, _ in first })
        var updated = built.threads
        for i in updated.indices where !built.forceExpanded.contains(updated[i].id) {
            if let expanded = currentExpanded[updated[i].id] { updated[i].isExpanded = expanded }
        }
        var (present, hidden, forceExpanded, snapshots) = (built.presentIDs, Set<UUID>(), Set<UUID>(), built.snapshotParentIDs)
        let allowedSnapshots = Set(
            current.filter {
                ($0.didLoadReplies && $0.isExpanded)
                    || (currentSnapshotParents.contains($0.id) && $0.isExpanded)
                    || ($0.isExpanded && !$0.posted.isEmpty)
            }.map(\.id)
        ).union(snapshots)
        insertOwnPosts(
            into: &updated, seenIDs: &present, hiddenByDelete: &hidden, forceExpanded: &forceExpanded,
            snapshotParentIDs: &snapshots, goneParents: built.goneParents, topExhausted: built.topNext == nil,
            readRootIDs: built.readRootIDs, cardPin: built.cardPin, allowedSnapshotParents: allowedSnapshots, context: context
        )
        return (updated, present, snapshots)
    }

    @discardableResult
    static func placeCard(
        _ found: CardFound, into threads: inout [SiteCommentThread],
        repliesByParent: [UUID: RawReplies] = [:], expandedIDs: Set<UUID> = [], context: PageContext
    ) -> (pin: CardPin, seenIDs: Set<UUID>, hiddenByDelete: Set<UUID>, forceExpanded: Set<UUID>) {
        var (seenIDs, hiddenByDelete, forceExpanded) = (Set(threads.flatMap { [$0.id] + $0.replies.map(\.id) }), Set<UUID>(), Set<UUID>())
        let comment = ownComment(found.comment, account: context.account, ownID: context.ownID)
        guard let parent = found.parent else {
            guard !threads.contains(where: { $0.id == comment.id }), seenIDs.insert(comment.id).inserted else {
                return (CardPin(), seenIDs, hiddenByDelete, forceExpanded)
            }
            var thread = SiteCommentThread(root: comment)
            if let rawReplies = repliesByParent[comment.id] {
                let res = applyReplies(rawReplies, to: &thread, context: context)
                seenIDs.formUnion(res.presentIDs); hiddenByDelete.formUnion(res.hiddenByDelete)
            }
            thread.isExpanded = expandedIDs.contains(comment.id)
            threads.insert(thread, at: 0)
            return (CardPin(rootID: comment.id), seenIDs, hiddenByDelete, forceExpanded)
        }
        let parentRoot = rootRow(parent, context: context, hidden: &hiddenByDelete)
        func attachReply(to thread: inout SiteCommentThread, seenIDs: inout Set<UUID>, forceExpanded: inout Set<UUID>) -> UUID? {
            var pinnedReplyID: UUID?
            if thread.didLoadReplies {
                if !thread.replies.contains(where: { $0.id == comment.id }), seenIDs.insert(comment.id).inserted {
                    insertPinnedReply(comment, into: &thread.replies); pinnedReplyID = comment.id
                }
            } else if seenIDs.insert(comment.id).inserted {
                let pending = thread.replies.filter { $0.isPending && $0.id != comment.id }
                thread.replies = [comment] + pending
                thread.earlierReplies = max(0, thread.root.replyCount - thread.replies.count)
                pinnedReplyID = comment.id
            }
            thread.isExpanded = true; forceExpanded.insert(parent.id)
            return pinnedReplyID
        }
        if let index = threads.firstIndex(where: { $0.id == parent.id }) {
            var updated = parentRoot
            updated.replyCount += threads[index].replies.filter(\.isPending).count
            threads[index].root = updated
            let replyID = attachReply(to: &threads[index], seenIDs: &seenIDs, forceExpanded: &forceExpanded)
            return (CardPin(replyID: replyID), seenIDs, hiddenByDelete, forceExpanded)
        }
        seenIDs.insert(parent.id)
        var thread = SiteCommentThread(root: parentRoot)
        if let rawReplies = repliesByParent[parent.id] {
            let res = applyReplies(rawReplies, to: &thread, context: context)
            seenIDs.formUnion(res.presentIDs); hiddenByDelete.formUnion(res.hiddenByDelete)
        }
        let replyID = attachReply(to: &thread, seenIDs: &seenIDs, forceExpanded: &forceExpanded)
        threads.insert(thread, at: 0)
        return (CardPin(rootID: parent.id, replyID: replyID), seenIDs, hiddenByDelete, forceExpanded)
    }

    private static func insertPinnedReply(_ comment: SiteComment, into replies: inout [SiteComment]) {
        let at = replies.firstIndex { $0.isPending || $0.created > comment.created } ?? replies.count
        replies.insert(comment, at: at)
    }

    /// Inserts local own posts (pending or confirmed) absent from the read. Own replies show only
    /// under a parent thread the sheet has loaded and expanded (or the card-pinned reply's parent),
    /// and append a parent snapshot only when that parent was already showing replies before leaving
    /// the loaded top-level window (Codex round 55, items 1–3; tier 1, ea8127d8d).
    static func insertOwnPosts(
        into threads: inout [SiteCommentThread], seenIDs: inout Set<UUID>,
        hiddenByDelete: inout Set<UUID>, forceExpanded: inout Set<UUID>, snapshotParentIDs: inout Set<UUID>,
        goneParents: Set<UUID>, topExhausted: Bool, readRootIDs: Set<UUID>,
        cardPin: CardPin = .init(), allowedSnapshotParents: Set<UUID> = [], context: PageContext
    ) {
        for post in context.ownPosts where !context.deleting.contains(post.comment.id)
            && !isHidden(post.comment, context.blocked) && !seenIDs.contains(post.comment.id)
        {
            let row = ownComment(post.comment, account: context.account, ownID: context.ownID)
            guard let parent = post.parent else {
                seenIDs.insert(row.id)
                threads.insert(SiteCommentThread(root: row), at: 0)
                continue
            }
            if goneParents.contains(parent.id) || (topExhausted && !readRootIDs.contains(parent.id)) { continue }
            if let index = threads.firstIndex(where: { $0.id == parent.id }) {
                let isCardPinnedParent = cardPin.replyID.map { replyID in
                    threads[index].replies.contains { $0.id == replyID }
                } == true
                // Never add replies to an unloaded or collapsed parent; keep the local copy until a
                // read contains it or shows its parent gone (tier 1, ea8127d8d).
                guard (threads[index].didLoadReplies && threads[index].isExpanded)
                    || isCardPinnedParent
                    || snapshotParentIDs.contains(parent.id)
                else { continue }
                seenIDs.insert(row.id)
                threads[index].replies.append(row)
                threads[index].posted.insert(row.id)
                if row.isPending { threads[index].root.replyCount += 1; forceExpanded.insert(parent.id) }
                else {
                    if snapshotParentIDs.contains(parent.id) { threads[index].root.replyCount = max(threads[index].root.replyCount, parent.replyCount) }
                    threads[index].root.replyCount = max(threads[index].root.replyCount, threads[index].replies.count)
                }
                if !threads[index].didLoadReplies && (!row.isPending || threads[index].earlierReplies > 0) {
                    threads[index].earlierReplies = max(0, threads[index].root.replyCount - threads[index].replies.count)
                }
                threads[index].isExpanded = true
            } else if allowedSnapshotParents.contains(parent.id), !isHidden(parent, context.blocked) {
                var thread = SiteCommentThread(root: rootRow(parent, context: context, hidden: &hiddenByDelete))
                thread.replies = [row]; thread.posted = [row.id]; thread.isExpanded = true
                thread.root.replyCount = max(thread.root.replyCount, 1)
                thread.earlierReplies = max(0, thread.root.replyCount - 1)
                if row.isPending { forceExpanded.insert(parent.id) }
                seenIDs.insert(parent.id); seenIDs.insert(row.id); snapshotParentIDs.insert(parent.id)
                threads.append(thread)
            }
        }
    }

    /// Applies fetched reply pages onto a thread in server order, merging any card-pinned reply
    /// into its server position and keeping local own replies last (Codex round 55, items 1–2).
    @discardableResult
    static func applyReplies(
        _ rawReplies: RawReplies, to thread: inout SiteCommentThread, replacing: Bool = true,
        pinnedReply: SiteComment? = nil, includeOwnPosts: Bool = false, context: PageContext
    ) -> PageResult {
        let ownReplyIDs = includeOwnPosts ? Set(context.ownPosts.filter { $0.parentID == thread.id }.map(\.comment.id)) : []
        var (seenIDs, hiddenByDelete, list, serverIDs, omittedByDelete) = (Set<UUID>(), Set<UUID>(), [SiteComment](), Set<UUID>(), 0)
        if !replacing {
            for reply in thread.replies where !reply.isPending && !ownReplyIDs.contains(reply.id)
                && reply.id != pinnedReply?.id && !isHidden(reply, context.blocked) && seenIDs.insert(reply.id).inserted
            {
                if context.deleting.contains(reply.id) { hiddenByDelete.insert(reply.id); omittedByDelete += 1; continue }
                list.append(reply)
            }
        }
        let beforeIncoming = list.count
        for reply in rawReplies.comments where !isHidden(reply, context.blocked) && seenIDs.insert(reply.id).inserted {
            serverIDs.insert(reply.id)
            if context.deleting.contains(reply.id) { hiddenByDelete.insert(reply.id); omittedByDelete += 1; continue }
            list.append(ownComment(reply, account: context.account, ownID: context.ownID))
        }
        let addedVisible = list.count > beforeIncoming
        var pinnedResolved = false
        if let pinnedReply {
            if seenIDs.contains(pinnedReply.id) || rawReplies.next == nil {
                pinnedResolved = true
            } else if !isHidden(pinnedReply, context.blocked), !context.deleting.contains(pinnedReply.id), seenIDs.insert(pinnedReply.id).inserted {
                insertPinnedReply(ownComment(pinnedReply, account: context.account, ownID: context.ownID), into: &list)
            }
        }
        var posted: Set<UUID> = []
        if includeOwnPosts {
            for post in context.ownPosts where post.parentID == thread.id && !context.deleting.contains(post.comment.id)
                && !isHidden(post.comment, context.blocked) && seenIDs.insert(post.comment.id).inserted
            {
                let row = ownComment(post.comment, account: context.account, ownID: context.ownID)
                list.append(row); posted.insert(row.id)
            }
        }
        (thread.replies, thread.posted, thread.hasMoreReplies, thread.cursor, thread.didLoadReplies, thread.earlierReplies)
            = (list, posted, rawReplies.next != nil, rawReplies.next, true, 0)
        if omittedByDelete > 0 { thread.root.replyCount = max(list.count, thread.root.replyCount - omittedByDelete) }
        return PageResult(addedVisible: addedVisible, hiddenByDelete: hiddenByDelete, presentIDs: seenIDs, pinnedResolved: pinnedResolved, serverIDs: serverIDs)
    }

    /// Applies a top-level page onto the sheet's threads, moving any card-pinned root or local
    /// parent snapshot into its server position once paging reaches it (Codex round 55, items 3–4).
    static func applyTopPage(
        _ page: SiteCommentsPage, to threads: inout [SiteCommentThread], replacing: Bool,
        pinnedRootID: UUID?, snapshotParentIDs: Set<UUID> = [], context: PageContext
    ) -> PageResult {
        var (hiddenByDelete, movable, resolvedRoots, trailingSnapshots) = (Set<UUID>(), [UUID: SiteCommentThread](), Set<UUID>(), [SiteCommentThread]())
        if !replacing {
            let pageIDs = Set(page.comments.filter { !isHidden($0, context.blocked) && !context.deleting.contains($0.id) }.map(\.id))
            let topOwnIDs = Set(context.ownPosts.filter { $0.parent == nil }.map(\.comment.id))
            for id in snapshotParentIDs.union(topOwnIDs).union(pinnedRootID.map { [$0] } ?? []).intersection(pageIDs) {
                if let idx = threads.firstIndex(where: { $0.id == id }) {
                    movable[id] = threads.remove(at: idx); resolvedRoots.insert(id)
                }
            }
            let remaining = snapshotParentIDs.subtracting(resolvedRoots)
            if !remaining.isEmpty {
                trailingSnapshots = threads.filter { remaining.contains($0.id) }
                threads.removeAll { remaining.contains($0.id) }
            }
        }
        var (seenIDs, incoming, serverIDs) = (replacing ? Set<UUID>() : Set(threads.map(\.id)), [SiteCommentThread](), Set<UUID>())
        for comment in page.comments where !isHidden(comment, context.blocked) && seenIDs.insert(comment.id).inserted {
            serverIDs.insert(comment.id)
            if context.deleting.contains(comment.id) {
                hiddenByDelete.insert(comment.id)
                guard comment.replyCount > 0 || context.ownPosts.contains(where: { $0.parentID == comment.id && !context.deleting.contains($0.comment.id) }) else { continue }
            }
            let own = rootRow(comment, context: context, hidden: &hiddenByDelete)
            if var moved = movable[comment.id] {
                moved.root = own
                moved.root.replyCount += moved.replies.filter(\.isPending).count
                if moved.earlierReplies > 0 { moved.earlierReplies = max(0, moved.root.replyCount - moved.replies.count) }
                incoming.append(moved)
            } else {
                var thread = SiteCommentThread(root: own)
                if let res = applyHiddenReplies(page.hiddenReplies[comment.id], to: &thread, context: context) {
                    seenIDs.formUnion(res.presentIDs); hiddenByDelete.formUnion(res.hiddenByDelete)
                }
                if thread.onlyHidden, thread.replies.isEmpty { continue }
                incoming.append(thread)
            }
        }
        // A later page of the hidden list with more replies to a comment already in it.
        if !replacing {
            for index in threads.indices where threads[index].onlyHidden {
                if let res = applyHiddenReplies(page.hiddenReplies[threads[index].id], to: &threads[index], context: context) {
                    seenIDs.formUnion(res.presentIDs); hiddenByDelete.formUnion(res.hiddenByDelete)
                }
            }
        }
        var snapshots: Set<UUID> = []
        if replacing {
            threads = incoming
            var forceExpanded: Set<UUID> = []
            insertOwnPosts(
                into: &threads, seenIDs: &seenIDs, hiddenByDelete: &hiddenByDelete, forceExpanded: &forceExpanded,
                snapshotParentIDs: &snapshots, goneParents: [], topExhausted: page.next == nil,
                readRootIDs: Set(page.comments.map(\.id)), context: context
            )
        } else { threads += incoming + trailingSnapshots }
        return PageResult(
            addedVisible: !incoming.isEmpty, hiddenByDelete: hiddenByDelete, presentIDs: seenIDs,
            pinnedResolved: false, resolvedRoots: resolvedRoots, serverIDs: serverIDs, snapshotParents: snapshots
        )
    }

    private static func rootRow(_ comment: SiteComment, context: PageContext, hidden: inout Set<UUID>) -> SiteComment {
        if context.deleting.contains(comment.id) { hidden.insert(comment.id); return deletedPlaceholder(from: comment) }
        return ownComment(comment, account: context.account, ownID: context.ownID)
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
        placeholder.isPinned = false
        return placeholder
    }
}
#endif
