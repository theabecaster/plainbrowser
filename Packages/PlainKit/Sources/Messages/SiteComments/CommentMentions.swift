import BrowserCore
import Foundation
import MessagesCore

// Comment mentions (docs/research/comment-mentions-design.md): what the comment sheet and the
// notification tap ask of Messages. The sheet owns only the composing; the engine owns delivery,
// the take-back after a Delete, Remove My Name's record and the 24-hour count, so they survive
// the sheet, a crash and a lost answer (design §2.2).

/// What a Post hands Messages before the request goes (design §2.2 step 1): the recipients
/// freeze here. Try Again with the same draft hands the same value again.
public struct CommentMentionDraft: Hashable, Sendable {
    /// The post's id, its retry key.
    public var commentID: UUID
    public var host: String
    /// The page the capsule showed, exactly as shown; nil when the writer left it out or it fails
    /// the rules (`CommentMentionRules.sendablePage`). Checked again here.
    public var page: String?
    /// The friends the field's tokens name (account ids), at most
    /// `FixedChoices.commentMentionsPerComment`. Nobody outside this set is ever told.
    public var recipients: [String]
    /// The account that tapped Post (its account id); the post is sent only while it is the
    /// account signed in, and its request is signed only as it. Nil: the account signed in when
    /// the post reaches Messages.
    public var account: String?

    public init(commentID: UUID, host: String, page: String?, recipients: [String], account: String? = nil) {
        self.commentID = commentID
        self.host = host
        self.page = page
        self.recipients = recipients
        self.account = account
    }
}

/// What a Delete tapped in the sheet comes to (design §2.2 step 5, D5).
public enum CommentDeleteOutcome: Hashable, Sendable {
    /// Tapped more than 2 minutes after the comment's own time: the sheet deletes as it always
    /// has; Messages owns nothing and takes nothing back.
    case outsideWindow
    /// The server deleted it; the mention cards are being taken back.
    case deleted
    /// The comment is certainly still there (a refusal, or the first request never left): it
    /// comes back with "Couldn't delete." and the cards stay.
    case notDeleted(CommentsError)
    /// No definite answer yet: the comment stays hidden (`MessagesService.commentsDeleting`)
    /// while Messages repeats the delete. A later confirmation or refusal reaches every open
    /// thread through `MessagesService.readCommentDeleteConfirmations` and
    /// `MessagesService.readCommentDeleteRefusals`.
    case pending
}

/// A completed Remove My Name (comment mentions, design §1.4): delivered to every open comment
/// sheet so a removal from Passport or Messages updates its rows (independent round 45, item 2).
public struct CommentNameRemoval: Hashable, Sendable {
    public var commentID: UUID
    public var accountID: String

    public init(commentID: UUID, accountID: String) {
        self.commentID = commentID
        self.accountID = accountID
    }
}

/// A tap on a mention row, as its `userInfo` carries it (design §3): ids only, never the page.
public struct CommentMentionTap: Hashable, Sendable {
    /// The account the row was made for.
    public var accountID: String
    public var conversationID: String
    /// The card's client id.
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
    /// Posts a comment that mentions friends (design §2.2 steps 1 to 4). The recipients freeze
    /// first; `post` then runs (the sheet's own `CommentsClient.post`, with the mentions), and
    /// its answer decides every card: each frozen friend still a friend, not blocked, and in the
    /// answer's `mentions` gets one card in your DM. An answer without `mentions` sends none. A
    /// lost answer is settled later by reading the comment. The post and its cards run to the
    /// end even if the sheet closes meanwhile. A draft with no recipients only posts.
    public func postComment(
        _ draft: CommentMentionDraft, post: @escaping @Sendable () async throws(CommentsError) -> Comment
    ) async throws(CommentsError) -> Comment {
        let result = await backend.postComment(draft) {
            do throws(CommentsError) { return .success(try await post()) } catch { return .failure(error) }
        }
        return try result.get()
    }

    /// How many mention cards each friend got from this account in the last 24 hours (design
    /// §2.3), this comment's own rows left out (a comment's own rows are its reservations). Read
    /// when the field takes focus, after each post and change to a DM, and once more at Post. A
    /// friend at `FixedChoices.commentMentionsPerFriendPerDay` is left out of the strip.
    public func commentMentionCounts(for accountIDs: [String], excluding commentID: UUID? = nil) async -> [String: Int] {
        await backend.commentMentionCounts(accountIDs: accountIDs, excluding: commentID)
    }

    /// Deletes one's own comment. Within 2 minutes of the comment's own time the delete is
    /// Messages' (design §2.2 step 5): it repeats until the server answers for certain, and a
    /// deleted comment's mention cards are taken back. Outside the window: `.outsideWindow`.
    /// `account`: the account that tapped Delete; the DELETE goes only while it is signed in.
    public func deleteComment(_ id: UUID, host: String, tappedAt: Date = Date(), as account: String? = nil) async -> CommentDeleteOutcome {
        await backend.deleteComment(id, host: host, tappedAt: tappedAt, account: account)
    }

    /// Remove My Name from a comment, from an incoming mention card's menu (design §1.4). On the
    /// server's yes the card's menu no longer offers it (`CommentMentionCard.nameRemoved`).
    /// `account`: the account that tapped; the request goes only while it is signed in.
    public func removeMyName(fromComment id: UUID, as account: String? = nil) async throws(CommentsError) {
        try await backend.removeMyName(fromComment: id, account: account).get()
    }

    /// Your Name in Comments (design §1.4a): one page of the comments that show this account's
    /// name, newest first. `cursor`: the page before's (nil: the first page). `account`: the
    /// account that opened the list; the read goes only while it is signed in, and an answer
    /// that comes back after a Sign Out or an account switch is not given.
    public func namesInComments(cursor: String? = nil, as account: String? = nil) async throws(CommentsError) -> CommentNamesPage {
        try await backend.namesInComments(cursor: cursor, account: account).get()
    }

    /// The tap's check (design §3 step 3): the stored card a mention row names, when it is still
    /// a mention card this account may open (the same account; there, not unsent, hidden or
    /// under Hide Media; an accepted DM, not a request; the sender not blocked). Nil sends the
    /// tap down the chat path.
    public func commentMentionTarget(for tap: CommentMentionTap) async -> CommentMentionTarget? {
        await backend.commentMentionTarget(for: tap)
    }

    /// A mention row's tap (design §3 step 2): a catch-up made after the tap, so the check that
    /// follows reads what the server has now (an unsend, a hide, a block, the card itself when the
    /// push came before the stream). False when the server could not be reached; the caller
    /// bounds the wait (`NotificationChoices.openWait`).
    public func catchUpForCommentMention() async -> Bool {
        await backend.commentMentionCatchUp()
    }

    /// Clear History and Data (design §2.2): every row of comment mentions goes. False when they
    /// could not be removed (the clear then reports a failure).
    @discardableResult
    public func clearCommentMentions() async -> Bool {
        await backend.clearCommentMentions()
    }

    // A pending Delete refused in the end (design §2.2 step 5). Every open thread that hid the
    // comment puts it back with "Couldn't delete.", whichever looks first: each thread reads the
    // refusals through its own reader, and reading takes nothing from another thread.

    /// An open thread starts following refusals: it reads each one that arrives from now on, and
    /// none from before (it has hidden nothing yet). `endReadingCommentDeleteRefusals` when it
    /// closes.
    public func beginReadingCommentDeleteRefusals() -> UUID {
        let reader = UUID()
        commentDeleteRefusalReaders[reader] = commentDeleteRefusalCount
        return reader
    }

    /// The comments whose pending Delete was refused since this reader last read, oldest first.
    /// A refusal every open reader has read is forgotten.
    public func readCommentDeleteRefusals(_ reader: UUID) -> [UUID] {
        guard let read = commentDeleteRefusalReaders[reader] else { return [] }
        let new = commentDeleteRefusals.filter { $0.count > read }.map { $0.comment }
        commentDeleteRefusalReaders[reader] = commentDeleteRefusalCount
        forgetReadCommentDeleteRefusals()
        return new
    }

    /// The thread closed: what only it had left to read is forgotten.
    public func endReadingCommentDeleteRefusals(_ reader: UUID) {
        guard commentDeleteRefusalReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentDeleteRefusals()
    }

    /// The engine's refusal (`MessagesBackendEvent.commentDeleteRefused`). Its row is already
    /// gone, so the comment leaves `commentsDeleting` at once: a read from now on lists it, ahead
    /// of the engine's own publication. With no thread open nobody hid it, and nothing is kept.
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

    // A Delete confirmed by the server (Codex round 49, item 2). Every open thread reads
    // confirmations through its own reader so a fast Delete whose pending-set publication was
    // overtaken still reaches every sheet without relying on snapshot diffs.

    /// An open thread starts following confirmed Deletes from now on.
    /// `endReadingCommentDeleteConfirmations` when it closes.
    public func beginReadingCommentDeleteConfirmations() -> UUID {
        let reader = UUID()
        commentDeleteConfirmReaders[reader] = commentDeleteConfirmCount
        return reader
    }

    /// The comments whose Delete was confirmed since this reader last read, oldest first. A
    /// confirmation every open reader has read is forgotten.
    public func readCommentDeleteConfirmations(_ reader: UUID) -> [UUID] {
        guard let read = commentDeleteConfirmReaders[reader] else { return [] }
        let new = commentDeleteConfirms.filter { $0.count > read }.map { $0.comment }
        commentDeleteConfirmReaders[reader] = commentDeleteConfirmCount
        forgetReadCommentDeleteConfirmations()
        return new
    }

    /// The thread closed: what only it had left to read is forgotten.
    public func endReadingCommentDeleteConfirmations(_ reader: UUID) {
        guard commentDeleteConfirmReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentDeleteConfirmations()
    }

    /// The engine's confirmation (`MessagesBackendEvent.commentDeleteConfirmed`): the comment
    /// leaves `commentsDeleting` at once, ahead of the engine's snapshot publication. With no
    /// thread open nothing is kept.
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

    // Pending Deletes discarded by Clear History and Data (Codex round 53, item 3). Every open
    // sheet reads cancellations through its own reader, releases local hiding and re-reads.

    /// An open thread starts following cancelled pending Deletes from now on.
    /// `endReadingCommentDeleteCancellations` when it closes.
    public func beginReadingCommentDeleteCancellations() -> UUID {
        let reader = UUID()
        commentDeleteCancelReaders[reader] = commentDeleteCancelCount
        return reader
    }

    /// The comments whose pending Delete Clear History discarded since this reader last read,
    /// oldest first. A cancellation every open reader has read is forgotten.
    public func readCommentDeleteCancellations(_ reader: UUID) -> [UUID] {
        guard let read = commentDeleteCancelReaders[reader] else { return [] }
        let new = commentDeleteCancels.filter { $0.count > read }.map { $0.comment }
        commentDeleteCancelReaders[reader] = commentDeleteCancelCount
        forgetReadCommentDeleteCancellations()
        return new
    }

    /// The thread closed: what only it had left to read is forgotten.
    public func endReadingCommentDeleteCancellations(_ reader: UUID) {
        guard commentDeleteCancelReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentDeleteCancellations()
    }

    /// The engine's cancellation (`MessagesBackendEvent.commentDeletesCancelled`): drops the ids
    /// from `commentsDeleting` at once and delivers them to every open reader.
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

    // A completed Remove My Name (independent round 45, item 2). Every open comment sheet reads
    // removals through its own reader so a removal from Passport or Messages updates open rows
    // without one sheet taking events from another.

    /// An open thread starts following completed Remove My Name calls from now on.
    /// `endReadingCommentNameRemovals` when it closes.
    public func beginReadingCommentNameRemovals() -> UUID {
        let reader = UUID()
        commentNameRemovalReaders[reader] = commentNameRemovalCount
        return reader
    }

    /// The removals completed since this reader last read, oldest first. A removal every open
    /// reader has read is forgotten.
    public func readCommentNameRemovals(_ reader: UUID) -> [CommentNameRemoval] {
        guard let read = commentNameRemovalReaders[reader] else { return [] }
        let new = commentNameRemovals.filter { $0.count > read }.map { $0.removal }
        commentNameRemovalReaders[reader] = commentNameRemovalCount
        forgetReadCommentNameRemovals()
        return new
    }

    /// The thread closed: what only it had left to read is forgotten.
    public func endReadingCommentNameRemovals(_ reader: UUID) {
        guard commentNameRemovalReaders.removeValue(forKey: reader) != nil else { return }
        forgetReadCommentNameRemovals()
    }

    /// The engine's removal (`MessagesBackendEvent.commentNameRemoved`): with no thread open
    /// nothing is kept.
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
