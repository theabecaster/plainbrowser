#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages

/// The sheet's client over Messages' `SiteCommentsFeed`: the same calls, in the sheet's types and
/// failures. Reads carry no account (the feed's client reads over its own session); writes use
/// Messages' signed-in session.
nonisolated struct LiveSiteCommentsClient: SiteCommentsClient {
    let feed: SiteCommentsFeed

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
            return (Self.comment(found.comment), found.parent.map(Self.comment))
        } catch {
            throw Self.readError(error)
        }
    }

    // MARK: The sheet's types

    static func comment(_ item: SiteCommentItem) -> SiteComment {
        let comment = item.comment
        return SiteComment(
            id: comment.id, authorID: comment.authorID, handle: comment.handle, isOwn: item.isOwn, replyTo: comment.replyToHandle,
            body: comment.body, created: comment.created, likeCount: comment.likeCount, isLiked: item.isLiked,
            replyCount: comment.replyCount, state: comment.isDeleted ? .deleted : .visible
        )
    }

    static func page(_ page: SiteCommentsFeedPage) -> SiteCommentsPage {
        SiteCommentsPage(comments: page.items.map(comment), next: page.next, isReadOnly: page.isReadOnly)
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
