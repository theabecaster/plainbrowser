#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages

/// What the sheet's client asks Messages for comment mentions (docs/research/
/// comment-mentions-design.md §2.2, §1.4): the post whose answer decides the cards, the Delete
/// within 2 minutes that takes them back, and Remove My Name. `MessagesService` in the app; the
/// engine behind it owns each one, so it survives the sheet.
@MainActor protocol SiteCommentMentionsOwner: AnyObject, Sendable {
    func postComment(
        _ draft: CommentMentionDraft, post: @escaping @Sendable () async throws(CommentsError) -> Comment
    ) async throws(CommentsError) -> Comment
    func deleteComment(_ id: UUID, host: String, tappedAt: Date, as account: String?) async -> CommentDeleteOutcome
    func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError)
}

extension MessagesService: SiteCommentMentionsOwner {}

/// The sheet's client over Messages' `SiteCommentsFeed`: the same calls, in the sheet's types and
/// failures. Reads carry no account (the feed's client reads over its own session); writes use
/// Messages' signed-in session. A post that names friends, a Delete and Remove My Name go through
/// Messages (`mentions`), which owns their cards.
nonisolated struct LiveSiteCommentsClient: SiteCommentsClient {
    let feed: SiteCommentsFeed
    let mentions: any SiteCommentMentionsOwner

    func makeID() -> UUID { CommentsClient.makeID() }

    func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        do {
            return Self.page(try await feed.page(host: host, cursor: cursor))
        } catch {
            throw Self.readError(error)
        }
    }

    func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
        do {
            return Self.page(try await feed.replies(host: host, parent: parent, cursor: cursor))
        } catch {
            throw Self.actionError(error)
        }
    }

    func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
        do {
            var stored = Self.comment(try await feed.post(id: comment.id, host: host, parent: parent, replyTo: replyTo, body: comment.body))
            // The server names the replied-to handle only while that account exists.
            if stored.replyTo == nil, parent != nil { stored.replyTo = comment.replyTo }
            return stored
        } catch {
            throw Self.postFailure(error)
        }
    }

    /// A post that names friends (design §2.2): Messages freezes the recipients first, then sends
    /// the post with its `mentions`; the server's answer decides each card. The stored comment
    /// comes back with the mentions the server kept.
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        let draft = CommentMentionDraft(commentID: comment.id, host: host, page: mentioning.page, recipients: mentioning.recipients)
        let feed = feed
        let (id, body, sent) = (comment.id, comment.body, mentioning.mentions)
        do {
            let posted = try await mentions.postComment(draft) { () async throws(CommentsError) -> Comment in
                try await feed.post(id: id, host: host, parent: parent, replyTo: replyTo, body: body, mentions: sent).comment
            }
            var stored = Self.comment(posted, isOwn: true, isLiked: false)
            if stored.replyTo == nil, parent != nil { stored.replyTo = comment.replyTo }
            return stored
        } catch {
            throw Self.postFailure(error)
        }
    }

    /// Every post from the sheet, with or without names: Messages sends it only while `account`
    /// (the account that tapped Post) is signed in, and signs its request only as that account
    /// (`MessagesEngine.sending(as:_:)`); with names, it also freezes the recipients first.
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, as account: String?
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        let draft = CommentMentionDraft(
            commentID: comment.id, host: host, page: mentioning?.page, recipients: mentioning?.recipients ?? [], account: account
        )
        let feed = feed
        let (id, body, sent) = (comment.id, comment.body, mentioning?.mentions ?? [])
        do {
            let posted = try await mentions.postComment(draft) { () async throws(CommentsError) -> Comment in
                try await feed.post(id: id, host: host, parent: parent, replyTo: replyTo, body: body, mentions: sent).comment
            }
            var stored = Self.comment(posted, isOwn: true, isLiked: false)
            if stored.replyTo == nil, parent != nil { stored.replyTo = comment.replyTo }
            return stored
        } catch {
            throw Self.postFailure(error)
        }
    }

    func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
        try await removeMyName(from: comment, as: nil)
    }

    /// Remove My Name as `account`, the account that tapped: Messages sends it only while that
    /// account is signed in.
    func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError) {
        do {
            try await mentions.removeMyName(fromComment: comment, as: account)
        } catch {
            throw Self.actionError(error)
        }
    }

    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome {
        await deleteWithinWindow(comment, host: host, tappedAt: tappedAt, as: nil)
    }

    /// The Delete within the window as `account`, the account that tapped Delete.
    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date, as account: String?) async -> SiteCommentDeleteOutcome {
        switch await mentions.deleteComment(comment, host: host, tappedAt: tappedAt, as: account) {
        case .outsideWindow: .outsideWindow
        case .deleted: .deleted
        case .pending: .pending
        case .notDeleted(let error): .notDeleted(Self.actionError(error))
        }
    }

    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) {
        do {
            return try await feed.setLiked(liked, comment: comment)
        } catch {
            throw Self.actionError(error)
        }
    }

    func delete(_ comment: UUID) async throws(SiteCommentsActionError) {
        do {
            try await feed.delete(comment)
        } catch {
            throw Self.actionError(error)
        }
    }

    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {
        do {
            try await feed.report(comment, category: category.rawValue, note: note)
        } catch {
            throw Self.actionError(error)
        }
    }

    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
        do {
            guard let found = try await feed.one(host: host, id: comment) else { return nil }
            return (Self.comment(found.comment), found.parent.map { Self.comment($0) })
        } catch {
            throw Self.readError(error)
        }
    }

    func hidden(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        do {
            let page = try await feed.hidden(host: host, cursor: cursor)
            var answer = SiteCommentsPage(comments: page.roots.map { Self.comment($0) }, next: page.next)
            answer.hiddenReplies = page.replies.mapValues { $0.map { Self.comment($0) } }
            return answer
        } catch {
            throw Self.readError(error)
        }
    }

    func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment: UUID) async throws(SiteCommentsActionError) -> Int {
        do {
            return try await feed.setOwnerAct(act, on, comment: comment)
        } catch {
            throw Self.actionError(error)
        }
    }

    // MARK: The sheet's types

    static func comment(_ item: SiteCommentItem) -> SiteComment {
        var comment = comment(item.comment, isOwn: item.isOwn, isLiked: item.isLiked)
        comment.isPinned = item.isPinned
        return comment
    }

    /// The server's comment with what this phone knows of it. Its mentions are the ones the
    /// server stored (design §1.1): an answer without them (the feature off) has none.
    static func comment(_ comment: Comment, isOwn: Bool, isLiked: Bool) -> SiteComment {
        var shown = SiteComment(
            id: comment.id, authorID: comment.authorID, handle: comment.handle, isOwn: isOwn, replyTo: comment.replyToHandle,
            body: comment.body, created: comment.created, likeCount: comment.likeCount, isLiked: isLiked,
            replyCount: comment.replyCount, state: comment.isDeleted ? .deleted : .visible,
            mentions: (comment.mentions ?? []).map {
                SiteCommentMention(accountID: $0.accountID, handle: $0.handle, start: $0.start, length: $0.length, name: $0.name)
            }
        )
        shown.isHidden = comment.isHidden
        return shown
    }

    /// A page in the sheet's types; `mentionsOn` is the thread's own `"mentions": true`.
    static func page(_ page: SiteCommentsFeedPage) -> SiteCommentsPage {
        var answer = SiteCommentsPage(
            comments: page.items.map { comment($0) }, next: page.next, isReadOnly: page.isReadOnly, mentionsOn: page.mentionsOn
        )
        (answer.hasSiteTools, answer.isClaimed, answer.hiddenCount) = (page.hasSiteTools, page.isClaimed, page.hiddenCount)
        return answer
    }

    static func readError(_ error: CommentsError) -> SiteCommentsReadError {
        switch error {
        case .offline: .failed(.offline)
        case .off(.optedOut): .off(.optedOut)
        case .off(.globalOff): .off(.everywhere)
        case .off: .off(.host)
        default: .failed(.server)
        }
    }

    /// What an answer said about the thread or the account, if anything.
    static func change(_ error: CommentsError) -> SiteCommentsChange? {
        switch error {
        case .off: .off
        case .readOnly: .readOnly
        case .notSignedIn: .signedOut
        case .banned: .banned
        case .notFound: .gone
        default: nil
        }
    }

    static func actionError(_ error: CommentsError) -> SiteCommentsActionError {
        if let change = change(error) { return .changed(change) }
        return error == .offline ? .offline : .server
    }

    static func postFailure(_ error: CommentsError) -> SiteCommentsPostFailure {
        if let change = change(error) { return .changed(change) }
        switch error {
        case .offline: return .offline
        case .blockedText: return .blockedText
        case .linksNotAllowed: return .linksNotAllowed
        case .tooManyLinks: return .tooManyLinks
        case .blockedLink: return .blockedLink
        case .duplicate: return .duplicate
        case .limited(let seconds): return .limited(seconds: seconds)
        default: return .server
        }
    }
}
#endif
