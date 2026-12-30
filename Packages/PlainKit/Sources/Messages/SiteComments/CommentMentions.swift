import BrowserCore
import Foundation
import MessagesCore

// What the comment sheet and the notification tap ask of Messages. The sheet owns only the
// composing; the engine owns delivery, the take-back after a Delete, Remove My Name's record and
// the 24-hour count, so they survive the sheet, a crash and a lost answer.

/// What a Post hands Messages before the request goes: the recipients freeze here. Try Again with
/// the same draft hands the same value.
public struct CommentMentionDraft: Hashable, Sendable {
    /// The post's id, its retry key.
    public var commentID: UUID
    public var host: String
    /// The page the capsule showed; nil when the writer left it out or it fails the rules
    /// (`CommentMentionRules.sendablePage`).
    public var page: String?
    /// Account ids, at most `FixedChoices.commentMentionsPerComment`. Nobody outside this set is
    /// ever told.
    public var recipients: [String]
    /// The account that tapped Post: the post is sent only while it is signed in, and signed only
    /// as it. Nil: the account signed in when the post reaches Messages.
    public var account: String?

    public init(commentID: UUID, host: String, page: String?, recipients: [String], account: String? = nil) {
        self.commentID = commentID
        self.host = host
        self.page = page
        self.recipients = recipients
        self.account = account
    }
}

/// What a Delete tapped in the sheet comes to.
public enum CommentDeleteOutcome: Hashable, Sendable {
    /// Tapped more than 2 minutes after the comment's own time: the sheet deletes it, and Messages
    /// takes nothing back.
    case outsideWindow
    /// The mention cards are being taken back.
    case deleted
    /// The comment is certainly still there: it comes back with "Couldn't delete." and the cards
    /// stay.
    case notDeleted(CommentsError)
    /// No definite answer yet: the comment stays hidden (`MessagesService.commentsDeleting`) while
    /// Messages repeats the delete. Every open thread then reads the confirmation or refusal.
    case pending
}

/// A completed Remove My Name, delivered to every open comment sheet.
public struct CommentNameRemoval: Hashable, Sendable {
    public var commentID: UUID
    public var accountID: String

    public init(commentID: UUID, accountID: String) {
        self.commentID = commentID
        self.accountID = accountID
    }
}

/// A tap on a mention row, as its `userInfo` carries it: ids only, never the page.
public struct CommentMentionTap: Hashable, Sendable {
    public var accountID: String
    public var conversationID: String
    public var messageID: String
    public var host: String
    public var comment: UUID

    public init(accountID: String, conversationID: String, messageID: String, host: String, comment: UUID) {
        self.accountID = accountID
        self.conversationID = conversationID
        self.messageID = messageID
        self.host = host
        self.comment = comment
    }
}

extension MessagesService {
    /// Posts a comment that mentions friends. The recipients freeze first; `post` then runs, and
    /// its answer decides every card: each frozen friend still a friend, not blocked, and in the
    /// answer's `mentions` gets one card in your DM. An answer without `mentions` sends none. A
    /// lost answer is settled later by reading the comment. It runs to the end even if the sheet
    /// closes meanwhile.
    public func postComment(
        _ draft: CommentMentionDraft, post: @escaping @Sendable () async throws(CommentsError) -> Comment
    ) async throws(CommentsError) -> Comment {
        let result = await backend.postComment(draft) {
            do throws(CommentsError) { return .success(try await post()) } catch { return .failure(error) }
        }
        return try result.get()
    }

    /// How many mention cards each friend got from this account in the last 24 hours, this
    /// comment's own rows left out (they are its reservations). A friend at
    /// `FixedChoices.commentMentionsPerFriendPerDay` is left out of the strip.
    public func commentMentionCounts(for accountIDs: [String], excluding commentID: UUID? = nil) async -> [String: Int] {
        await backend.commentMentionCounts(accountIDs: accountIDs, excluding: commentID)
    }

    /// Deletes one's own comment. Within 2 minutes of the comment's own time it repeats until the
    /// server answers for certain, and the mention cards are taken back. Outside the window:
    /// `.outsideWindow`. `account`: the account that tapped; the request goes only while it is
    /// signed in.
    public func deleteComment(_ id: UUID, host: String, tappedAt: Date = Date(), as account: String? = nil) async -> CommentDeleteOutcome {
        await backend.deleteComment(id, host: host, tappedAt: tappedAt, account: account)
    }

    /// Remove My Name from a comment. `account`: the account that tapped; the request goes only
    /// while it is signed in.
    public func removeMyName(fromComment id: UUID, as account: String? = nil) async throws(CommentsError) {
        try await backend.removeMyName(fromComment: id, account: account).get()
    }

    /// One page of the comments that show this account's name, newest first. `account`: the account
    /// that opened the list; an answer that comes back after a Sign Out or an account switch is not
    /// given.
    public func namesInComments(cursor: String? = nil, as account: String? = nil) async throws(CommentsError) -> CommentNamesPage {
        try await backend.namesInComments(cursor: cursor, account: account).get()
    }

    /// The stored card a mention row names, when this account may still open it (not unsent, hidden
    /// or under Hide Media; an accepted DM; the sender not blocked). Nil sends the tap down the
    /// chat path.
    public func commentMentionTarget(for tap: CommentMentionTap) async -> CommentMentionTarget? {
        await backend.commentMentionTarget(for: tap)
    }

    /// A catch-up made after a mention row's tap, so the check that follows reads what the server
    /// has now. False when the server could not be reached; the caller bounds the wait
    /// (`NotificationChoices.openWait`).
    public func catchUpForCommentMention() async -> Bool {
        await backend.commentMentionCatchUp()
    }

    /// Clear History and Data: every row of comment mentions goes. False when they could not be
    /// removed.
    @discardableResult
    public func clearCommentMentions() async -> Bool {
        await backend.clearCommentMentions()
    }

    // A pending Delete refused in the end. Each open thread reads the refusals through its own
    // reader, and takes nothing from another thread. The confirmations, cancellations and removals
    // below work the same way.

    /// Starts following refusals from now on. Call `endReadingCommentDeleteRefusals` when the
    /// thread closes.
    public func beginReadingCommentDeleteRefusals() -> UUID {
        let reader = UUID()
        commentDeleteRefusalReaders[reader] = commentDeleteRefusalCount
        return reader
    }

    /// The refusals since this reader last read, oldest first. One every open reader has read is
    /// forgotten.
    public func readCommentDeleteRefusals(_ reader: UUID) -> [UUID] {
        guard let read = commentDeleteRefusalReaders[reader] else { return [] }
        let new = commentDeleteRefusals.filter { $0.count > read }.map { $0.comment }
        commentDeleteRefusalReaders[reader] = commentDeleteRefusalCount
        forgetReadCommentDeleteRefusals()
        return new
    }

    public func endReadingCommentDeleteRefusals(_ reader: UUID) {
        guard commentDeleteRefusalReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentDeleteRefusals()
    }

    /// The comment leaves `commentsDeleting` at once, ahead of the engine's own publication, so a
    /// read from now on lists it. With no thread open nothing is kept.
    func commentDeleteRefused(_ id: UUID) {
        if commentsDeleting.contains(id) { commentsDeleting.remove(id) }
        commentDeleteRefusalCount += 1
        guard !commentDeleteRefusalReaders.isEmpty else { return }
        commentDeleteRefusals.append((count: commentDeleteRefusalCount, comment: id))
    }

    private func forgetReadCommentDeleteRefusals() {
        guard let oldest = commentDeleteRefusalReaders.values.min() else {
            commentDeleteRefusals.removeAll()
            return
        }
        commentDeleteRefusals.removeAll { $0.count <= oldest }
    }

    // A Delete confirmed by the server.

    public func beginReadingCommentDeleteConfirmations() -> UUID {
        let reader = UUID()
        commentDeleteConfirmReaders[reader] = commentDeleteConfirmCount
        return reader
    }

    public func readCommentDeleteConfirmations(_ reader: UUID) -> [UUID] {
        guard let read = commentDeleteConfirmReaders[reader] else { return [] }
        let new = commentDeleteConfirms.filter { $0.count > read }.map { $0.comment }
        commentDeleteConfirmReaders[reader] = commentDeleteConfirmCount
        forgetReadCommentDeleteConfirmations()
        return new
    }

    public func endReadingCommentDeleteConfirmations(_ reader: UUID) {
        guard commentDeleteConfirmReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentDeleteConfirmations()
    }

    /// The comment leaves `commentsDeleting` at once, ahead of the engine's own publication.
    func commentDeleteConfirmed(_ id: UUID) {
        if commentsDeleting.contains(id) { commentsDeleting.remove(id) }
        commentDeleteConfirmCount += 1
        guard !commentDeleteConfirmReaders.isEmpty else { return }
        commentDeleteConfirms.append((count: commentDeleteConfirmCount, comment: id))
    }

    private func forgetReadCommentDeleteConfirmations() {
        guard let oldest = commentDeleteConfirmReaders.values.min() else {
            commentDeleteConfirms.removeAll()
            return
        }
        commentDeleteConfirms.removeAll { $0.count <= oldest }
    }

    // Pending Deletes discarded by Clear History and Data: open sheets show the comments again.

    public func beginReadingCommentDeleteCancellations() -> UUID {
        let reader = UUID()
        commentDeleteCancelReaders[reader] = commentDeleteCancelCount
        return reader
    }

    public func readCommentDeleteCancellations(_ reader: UUID) -> [UUID] {
        guard let read = commentDeleteCancelReaders[reader] else { return [] }
        let new = commentDeleteCancels.filter { $0.count > read }.map { $0.comment }
        commentDeleteCancelReaders[reader] = commentDeleteCancelCount
        forgetReadCommentDeleteCancellations()
        return new
    }

    public func endReadingCommentDeleteCancellations(_ reader: UUID) {
        guard commentDeleteCancelReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentDeleteCancellations()
    }

    func commentDeletesCancelled(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            if commentsDeleting.contains(id) { commentsDeleting.remove(id) }
            commentDeleteCancelCount += 1
            if !commentDeleteCancelReaders.isEmpty {
                commentDeleteCancels.append((count: commentDeleteCancelCount, comment: id))
            }
        }
    }

    private func forgetReadCommentDeleteCancellations() {
        guard let oldest = commentDeleteCancelReaders.values.min() else {
            commentDeleteCancels.removeAll()
            return
        }
        commentDeleteCancels.removeAll { $0.count <= oldest }
    }

    // A completed Remove My Name.

    public func beginReadingCommentNameRemovals() -> UUID {
        let reader = UUID()
        commentNameRemovalReaders[reader] = commentNameRemovalCount
        return reader
    }

    public func readCommentNameRemovals(_ reader: UUID) -> [CommentNameRemoval] {
        guard let read = commentNameRemovalReaders[reader] else { return [] }
        let new = commentNameRemovals.filter { $0.count > read }.map { $0.removal }
        commentNameRemovalReaders[reader] = commentNameRemovalCount
        forgetReadCommentNameRemovals()
        return new
    }

    public func endReadingCommentNameRemovals(_ reader: UUID) {
        guard commentNameRemovalReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentNameRemovals()
    }

    func commentNameRemoved(_ commentID: UUID, accountID: String) {
        commentNameRemovalCount += 1
        guard !commentNameRemovalReaders.isEmpty else { return }
        commentNameRemovals.append((
            count: commentNameRemovalCount,
            removal: CommentNameRemoval(commentID: commentID, accountID: accountID.lowercased())
        ))
    }

    private func forgetReadCommentNameRemovals() {
        guard let oldest = commentNameRemovalReaders.values.min() else {
            commentNameRemovals.removeAll()
            return
        }
        commentNameRemovals.removeAll { $0.count <= oldest }
    }
}
