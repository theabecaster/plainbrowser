import BrowserCore
import Foundation
import PerfSignposts

/// Who is reading, as the phone knows it. Never sent: the friends and blocks are used only here.
public struct SiteCommentsViewer: Sendable, Equatable {
    public var accountID: String?
    /// The accounts sharing a conversation with this one that is not a pending request.
    public var friends: Set<String>
    public var blocked: Set<String>

    public init(accountID: String? = nil, friends: Set<String> = [], blocked: Set<String> = []) {
        self.accountID = accountID
        self.friends = friends
        self.blocked = blocked
    }
}

public struct SiteCommentItem: Hashable, Sendable {
    public var comment: Comment
    public var isOwn: Bool
    /// This phone liked it.
    public var isLiked: Bool
    /// The site's owner pinned it: first in the thread.
    public var isPinned = false
}

/// Comments a site's owner hid, and hidden replies under the comment they answer.
public struct SiteCommentsHiddenPage: Sendable {
    public var roots: [SiteCommentItem]
    /// By the comment they are under, newest first.
    public var replies: [UUID: [SiteCommentItem]]
    public var next: String?
}

public struct SiteCommentsFeedPage: Sendable {
    public var items: [SiteCommentItem]
    public var next: String?
    public var isReadOnly: Bool
    /// The field may offer mentions. Only a page of top-level comments says it.
    public var mentionsOn = false
    /// The first page of a thread only (`CommentsReadAnswer`).
    public var hasSiteTools = false
    public var isClaimed = false
    public var hiddenCount = 0
}

/// One host's thread for one reader. Comments by blocked accounts are left out, friends' comments
/// rise (ranked here, and looked up deeper in the thread without naming them), and the hearts this
/// phone filled are remembered. An actor, so decoding and ranking run off the main thread.
public actor SiteCommentsFeed {
    private let client: CommentsClient
    private let likes: CommentLikes
    private let viewer: @Sendable () async -> SiteCommentsViewer

    public init(client: CommentsClient, likes: CommentLikes, viewer: @escaping @Sendable () async -> SiteCommentsViewer) {
        self.client = client
        self.likes = likes
        self.viewer = viewer
    }

    /// A page of top-level comments. The first page also brings friends' comments from deeper in
    /// the thread. Each page is ranked within itself, so nothing on screen moves when the next one
    /// is appended.
    public func page(host: String, cursor: String?) async throws(CommentsError) -> SiteCommentsFeedPage {
        let answer = try await client.read(host: host, cursor: cursor)
        guard !answer.mode.isOff else { throw .off(answer.mode) }
        let viewer = await viewer()
        var comments = answer.comments
        if cursor == nil {
            let known = Set(comments.map(\.id))
            comments += await friendsDeeper(host: host, index: answer.index, viewer: viewer).filter { !known.contains($0.id) }
        }
        let shown = comments.filter { !isHidden($0, viewer) }
        let ranked = CommentRank.ordered(
            shown, id: \.id, created: \.created, likes: \.likeCount,
            isFriend: { $0.authorID.map(viewer.friends.contains) ?? false }
        )
        var items = await items(ranked, viewer)
        // The pinned comment comes first, once: its own place in the pages gives way to it.
        if let pinned = answer.pinned, !isHidden(pinned, viewer) {
            let own = await self.items([pinned], viewer)
            items.removeAll { $0.comment.id == pinned.id }
            items.insert(contentsOf: own.map { SiteCommentItem(comment: $0.comment, isOwn: $0.isOwn, isLiked: $0.isLiked, isPinned: true) }, at: 0)
        }
        return SiteCommentsFeedPage(
            items: items, next: answer.next, isReadOnly: answer.mode == .readOnly, mentionsOn: answer.mentionsOn,
            hasSiteTools: answer.hasSiteTools, isClaimed: answer.isClaimed, hiddenCount: answer.hiddenCount
        )
    }

    public func hidden(host: String, cursor: String?) async throws(CommentsError) -> SiteCommentsHiddenPage {
        let answer = try await client.hidden(host: host, cursor: cursor)
        let viewer = await viewer()
        var roots: [Comment] = [], replies: [UUID: [Comment]] = [:]
        for entry in answer.entries where !isHidden(entry.comment, viewer) {
            guard let parent = entry.parent else {
                roots.append(entry.comment)
                continue
            }
            guard !isHidden(parent, viewer) else { continue }
            if replies[parent.id] == nil { roots.append(parent) }
            replies[parent.id, default: []].append(entry.comment)
        }
        var items: [UUID: [SiteCommentItem]] = [:]
        for (parent, list) in replies { items[parent] = await self.items(list, viewer) }
        return SiteCommentsHiddenPage(roots: await self.items(roots, viewer), replies: items, next: answer.next)
    }

    public func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment id: UUID) async throws(CommentsError) -> Int {
        try await client.setOwnerAct(act, on, comment: id)
    }

    public func replies(host: String, parent: UUID, cursor: String?) async throws(CommentsError) -> SiteCommentsFeedPage {
        let answer = try await client.replies(host: host, parent: parent, cursor: cursor)
        let viewer = await viewer()
        return SiteCommentsFeedPage(items: await items(answer.replies.filter { !isHidden($0, viewer) }, viewer), next: answer.next, isReadOnly: false)
    }

    /// The comment a card names, with its parent for a reply; nil when it is gone, or hidden here.
    public func one(host: String, id: UUID) async throws(CommentsError) -> (comment: SiteCommentItem, parent: SiteCommentItem?)? {
        guard let found = try await client.one(host: host, id: id) else { return nil }
        let viewer = await viewer()
        guard !isHidden(found.comment, viewer), found.parent.map({ !isHidden($0, viewer) }) ?? true else { return nil }
        let both = await items([found.comment] + (found.parent.map { [$0] } ?? []), viewer)
        return (both[0], both.count > 1 ? both[1] : nil)
    }

    public func post(
        id: UUID, host: String, parent: UUID?, replyTo: String?, body: String, mentions: [CommentMentionOut] = []
    ) async throws(CommentsError) -> SiteCommentItem {
        let comment = try await client.post(id: id, host: host, parent: parent, replyTo: replyTo, body: body, mentions: mentions)
        return SiteCommentItem(comment: comment, isOwn: true, isLiked: false)
    }

    public func removeMention(_ id: UUID) async throws(CommentsError) {
        try await client.removeMention(id)
    }

    public func delete(_ id: UUID) async throws(CommentsError) {
        try await client.delete(id)
    }

    public func setLiked(_ liked: Bool, comment id: UUID) async throws(CommentsError) -> (isLiked: Bool, count: Int) {
        // If another account signed in while the request was away, nothing is remembered for it.
        let account = await viewer().accountID
        let answer = try await client.setLiked(liked, comment: id)
        if let account, await viewer().accountID == account { await likes.set(answer.isLiked, comment: id, account: account) }
        return answer
    }

    public func report(_ id: UUID, category: Int, note: String) async throws(CommentsError) {
        try await client.report(id, reportID: CommentsClient.makeID(), category: category, note: note)
    }

    // MARK: Pieces

    /// A deleted parent has no author and stays, so its sub-thread keeps its place.
    private func isHidden(_ comment: Comment, _ viewer: SiteCommentsViewer) -> Bool {
        comment.authorID.map(viewer.blocked.contains) ?? false
    }

    private func items(_ comments: [Comment], _ viewer: SiteCommentsViewer) async -> [SiteCommentItem] {
        let liked = await likes.liked(for: viewer.accountID)
        return comments.map {
            SiteCommentItem(comment: $0, isOwn: $0.authorID != nil && $0.authorID == viewer.accountID, isLiked: liked.contains($0.id))
        }
    }

    /// One `get` whenever the index holds enough distinct authors, with or without a friend among
    /// them. Only comments a friend really wrote join the page: a tag is 4 bytes, so another author
    /// can share it.
    private func friendsDeeper(host: String, index: [CommentIndexEntry], viewer: SiteCommentsViewer) async -> [Comment] {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.commentsFriends, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.commentsFriends, interval) }
        let friends = viewer.friends.subtracting(viewer.blocked)
        let tags = Set(friends.compactMap { CommentFriends.tag(host: host, accountID: $0) })
        var random = SystemRandomNumberGenerator()
        guard let ids = CommentFriends.lookup(index: Array(index.prefix(FixedChoices.commentIndexLimit)), friendTags: tags, using: &random),
              let found = try? await client.get(host: host, ids: ids) else { return [] }
        return found.filter { $0.parentID == nil && ($0.authorID.map(friends.contains) ?? false) }
    }
}
