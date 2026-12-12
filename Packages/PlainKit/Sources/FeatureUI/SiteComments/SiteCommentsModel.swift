#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Messages
import MessagesCore
import Observation
import os
import PerfSignposts
import SwiftUI
import UIKit

/// A page of a thread, as the server's read answers it (section 11).
nonisolated public struct SiteCommentsPage: Sendable {
    public var comments: [SiteComment]
    /// The next page's cursor, as the server gave it; nil at the end.
    public var next: String?
    /// `read_only`: the list shows, and nobody posts, replies or likes.
    public var isReadOnly: Bool
    /// The thread's answer said `"mentions": true` (comment mentions, design §1.1): the field may
    /// offer friends' names. Only a page of top-level comments says it.
    public var mentionsOn: Bool

    public var hasMore: Bool { next != nil }

    public init(comments: [SiteComment], next: String? = nil, isReadOnly: Bool = false, mentionsOn: Bool = false) {
        self.comments = comments
        self.next = next
        self.isReadOnly = isReadOnly
        self.mentionsOn = mentionsOn
    }
}

/// Why a read gave no page.
nonisolated public enum SiteCommentsReadError: Error, Equatable, Sendable {
    case failed(SiteCommentsLoadFailure)
    case off(SiteCommentsOff)
}

/// A like, delete or report that did not go through.
nonisolated public enum SiteCommentsActionError: Error, Equatable, Sendable {
    case offline, server
    case changed(SiteCommentsChange)
}

/// Where Site Comments come from: the shell's client over Messages' `SiteCommentsFeed` (reads
/// with no account on their own session, section 5), or a scripted one in UI tests.
nonisolated public protocol SiteCommentsClient: Sendable {
    /// A new comment's id (a UUIDv7): also its retry key.
    func makeID() -> UUID
    /// A page of top-level comments, ranked for this reader; `cursor` nil is the first page.
    func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage
    /// A page of a sub-thread's replies, oldest first.
    func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage
    /// Posts `comment` (its id is the retry key) and answers the stored comment. `replyTo` is the
    /// account replied to, for a reply to a reply.
    func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment
    /// Answers the server's truth: whether it is liked now, and the count.
    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int)
    func delete(_ comment: UUID) async throws(SiteCommentsActionError)
    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError)
    /// One comment by its id (a card in Messages), with its parent for a reply; nil when it is
    /// gone. A thread that is off throws: its state wins.
    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)?

    // Comment mentions (docs/research/comment-mentions-design.md). Defaults below for a client
    // without them: a post goes without its mentions, Remove My Name fails, a Delete is the
    // sheet's own.

    /// Posts a comment that names friends (design §2.2): Messages freezes the recipients
    /// (`mentioning.recipients`), the post carries `mentioning.mentions`, and the server's answer
    /// decides each card. Its id is the retry key, as for `post`.
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
    ) async throws(SiteCommentsPostFailure) -> SiteComment
    /// The post of a comment (with its mentions, if any) as `account`, the account that tapped
    /// Post (its id; nil when the sheet does not know it): the client sends it only while that
    /// account is signed in, and signs it only as that account.
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, as account: String?
    ) async throws(SiteCommentsPostFailure) -> SiteComment
    /// Remove My Name (design §1.4): this account's mention leaves the comment, for good.
    func removeMyName(from comment: UUID) async throws(SiteCommentsActionError)
    /// Remove My Name as `account`, the account that tapped (its id; nil when the sheet does not
    /// know it): the client sends it only while that account is signed in.
    func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError)
    /// A Delete of one's own comment (design §2.2 step 5, D5): within 2 minutes of the comment's
    /// own time Messages owns it and takes its mention cards back; `.outsideWindow` leaves it to
    /// `delete`.
    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome
    /// The Delete within the window as `account`, the account that tapped Delete.
    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date, as account: String?) async -> SiteCommentDeleteOutcome
}

extension SiteCommentsClient {
    /// A client that does not bind a post to an account (the fixtures) posts as before.
    public func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, as account: String?
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        if let mentioning { return try await post(comment, host: host, parent: parent, replyTo: replyTo, mentioning: mentioning) }
        return try await post(comment, host: host, parent: parent, replyTo: replyTo)
    }

    public func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await post(comment, host: host, parent: parent, replyTo: replyTo)
    }

    public func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
        throw .server
    }

    public func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome {
        .outsideWindow
    }

    /// A client that does not bind them to an account (the fixtures) sends them as before.
    public func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError) {
        try await removeMyName(from: comment)
    }

    public func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date, as account: String?) async -> SiteCommentDeleteOutcome {
        await deleteWithinWindow(comment, host: host, tappedAt: tappedAt)
    }
}

/// What a Post that names friends hands the client (comment mentions, design §2.2 step 1).
nonisolated public struct SiteCommentMentionPost: Hashable, Sendable {
    /// Each name's `@handle` in the body as sent (UTF-16 units), with its name when it passes the
    /// name rules.
    public var mentions: [CommentMentionOut]
    /// The friends the field named, by account: the frozen set. Nobody else is ever told.
    public var recipients: [String]
    /// The page the capsule showed, exactly as shown; nil when left out or not shown.
    public var page: String?

    public init(mentions: [CommentMentionOut], recipients: [String], page: String?) {
        self.mentions = mentions
        self.recipients = recipients
        self.page = page
    }
}

/// What a Delete tapped in the sheet came to (comment mentions, design §2.2 step 5).
nonisolated public enum SiteCommentDeleteOutcome: Equatable, Sendable {
    /// More than 2 minutes after the comment's own time: the sheet deletes as it always has.
    case outsideWindow
    case deleted
    /// Certainly still there (a refusal, or a first request that never left): it comes back
    /// with "Couldn't delete." (or the new state, for a change).
    case notDeleted(SiteCommentsActionError)
    /// No definite answer yet: it stays hidden while Messages repeats the delete.
    case pending
}

/// One top-level comment and what the sheet knows of its sub-thread.
nonisolated public struct SiteCommentThread: Identifiable, Equatable, Sendable {
    public var root: SiteComment
    /// The replies loaded so far, oldest first.
    public var replies: [SiteComment] = []
    public var isExpanded = false
    /// More replies exist than are loaded: "More Replies" shows under the last one.
    public var hasMoreReplies = false
    /// The next page of replies, as the server's last page named it. Replies posted here
    /// (`posted`) are not part of the pages; they stay after the loaded ones.
    public var cursor: String?
    public var didLoadReplies = false
    public var posted: Set<UUID> = []
    /// Opened at a shared reply: the reply alone under its parent, with the rest one tap above it.
    public var earlierReplies = 0

    public var id: UUID { root.id }

    public init(root: SiteComment) {
        self.root = root
    }
}

/// What an action needs before it can run: a tap while signed out opens the Passport screen, and
/// after sign-in the sheet does it once.
nonisolated public enum SiteCommentsIntent: Equatable, Sendable {
    case comment
    case reply(UUID)
    case like(UUID)
    case report(UUID)
    /// A commenter's username: their card, once signed in.
    case person(UUID)
    /// A friend a comment mentions (comment id, their account): their card, once signed in.
    case mention(UUID, account: String)
}

/// Where a tap on a commenter's username goes (docs/decisions.md, "Site Comments: a tap on a
/// person"), by who is looking and whose comment it is. One predicate: the row, VoiceOver and the
/// tests read it.
nonisolated public enum SiteCommentAuthorTap: Equatable, Sendable {
    /// Not a button: a deleted comment, one still posting, a banned reader, or a window without
    /// Messages' Passport.
    case none
    /// Signed out: the Passport's sign-in, then the card.
    case signIn
    /// Signed in, this phone still setting up Messages: the Passport, which says where it stands.
    case setup
    /// One's own comment: one's own Passport.
    case own
    /// Someone else's: their person card over the thread.
    case person
}

/// A commenter's card over the thread: the comment it was opened from, and the card's model.
public struct SiteCommentPerson: Identifiable {
    public let id = UUID()
    public let comment: SiteComment
    let card: PassportFoundModel
    /// `comments.person`, ended at the card's first frame.
    let interval: OSSignpostIntervalState
    /// Opened from a mention in the comment, not its author: the card's Report… is left out
    /// (Plain reports the comment's writer, from the comment's own menu).
    var isMention = false
}

/// The Site Comments sheet's state: one host's thread, the composer and what each action may do.
/// The sheet's data lives here, in memory, and goes when the sheet closes (`close`): every answer
/// that arrives later is dropped.
@MainActor @Observable public final class SiteCommentsModel {
    public let host: String
    public private(set) var phase = SiteCommentsPhase.loading
    /// The thread is still loading after `FixedChoices.commentsLoadingDelay`.
    public private(set) var showsSpinner = false
    public private(set) var threads: [SiteCommentThread] = []
    /// More top-level comments exist than are loaded: the next page loads as the last one shows.
    public private(set) var hasMore = false
    /// The last next page failed (review §4: it failed silently): the list's foot says so, with
    /// Try Again.
    public private(set) var moreFailed = false
    public private(set) var isReadOnly = false
    public private(set) var account: SiteCommentsAccount

    // The composer.
    /// The field's words, names as they show. Set here (a kept draft, a test), it is the field's
    /// text, with no names.
    public var draft: String {
        get { draftText }
        set {
            draftText = newValue
            if !syncingDraft { draftSetHere() }
        }
    }
    private var draftText = ""
    /// The comment being replied to: its sub-thread's root, the handle the capsule names and the
    /// author's account.
    public private(set) var replyTarget: (thread: UUID, handle: String, account: String?)?
    public private(set) var isPosting = false
    public private(set) var postFailure: SiteCommentsPostFailure?
    /// When a limit's wait ends: the line under the field counts down to it.
    public private(set) var limitEnds: Date?
    /// Bumped to put the caret in the field (Reply, a failed post's text coming back).
    public private(set) var focusRequests = 0

    /// A like or a delete that failed, in one line.
    public private(set) var toast: String?
    /// The comment the sheet was opened at (a card in Messages): its ground holds the accent.
    public private(set) var highlighted: UUID?
    /// The comment the sheet opened at, found in the thread (a card, a mention row's tap). Its
    /// row takes VoiceOver focus as it shows, and keeps a test-only identifier: never spoken, so
    /// a UI test can tell the row the route opened at from the rest.
    public private(set) var openedAt: UUID?
    /// The shared comment is gone: one line above the thread says so.
    public private(set) var showsGoneNotice = false
    /// Bumped with the comment the list should scroll to (a new post, the shared comment):
    /// `atTop` puts it at the list's top (a comment opened from a card: its first line is never
    /// above the header, however long it is), else it is brought to the middle. `reply` is the
    /// shared reply under that comment: where the parent alone fills the sheet (the accessibility
    /// sizes), the list goes to the reply itself.
    public private(set) var scrollTarget: (id: UUID, atTop: Bool, request: Int, reply: UUID?)?
    public var reporting: SiteComment?
    /// The commenter's card on screen over the thread.
    public var person: SiteCommentPerson?

    // Comment mentions (docs/research/comment-mentions-design.md).
    /// The thread's last top-level answer said `"mentions": true`: the field offers friends.
    public private(set) var mentionsOn = false
    /// The draft names a friend: the page capsule may show (design §2.1).
    public private(set) var draftHasMention = false
    /// The draft as Post sends it (every name as `@handle`), in scalars: what the counter counts.
    public private(set) var draftCount = 0
    /// The capsule's address, exactly as it will be sent; nil when the tab's page fails a rule.
    public private(set) var page: String?
    /// The capsule's `xmark` left the page out: for this draft (back with the next).
    public private(set) var pageRemoved = false
    /// The composer's layout the page is measured against: its inner width and the text size.
    /// Nil until the composer has laid out.
    public private(set) var pageLayout: PageLayout?
    /// The last measure: the address, the layout it was measured at, and whether it fits in 3
    /// lines there. The page shows (and goes) only while all of it is what holds now: a new
    /// address, a narrower composer or a larger text size shows nothing until measured again,
    /// so nothing leaves that was not on screen as it is (design §2.1).
    private var pageMeasure: PageMeasure?
    /// The text size now, read live: a change the composer has not laid out yet still stops the
    /// page (the measure keeps the size it was taken at).
    @ObservationIgnored var textSizeNow: @MainActor () -> UIContentSizeCategory = { UIApplication.shared.preferredContentSizeCategory }
    /// The strip above the field: its height, 0 when closed.
    public private(set) var stripHeight: CGFloat = 0
    /// The field has the caret.
    public private(set) var isFieldFocused = false
    /// Remove My Name failed: "Couldn't remove your name." with OK.
    public var removeNameFailed = false

    @ObservationIgnored public var onDone: () -> Void = {}
    /// A link in a comment was tapped: the shell opens it in a new tab and closes the sheet. The
    /// comment's top-level id comes with it: reopening the thread starts there.
    @ObservationIgnored public var onOpenLink: (URL, UUID) -> Void = { _, _ in }
    /// A signed-out tap on an action that needs an account: the shell shows the Passport screen,
    /// and after a sign-in calls `signedIn(as:resuming:)`.
    @ObservationIgnored public var onNeedsPassport: (SiteCommentsIntent) -> Void = { _ in }
    @ObservationIgnored public var onSendInMessages: (SiteComment) -> Void = { _ in }
    /// "Add @leo": Add Friends with the author found (docs/research/add-friends-redesign.md §3.5).
    /// Nil: the menu leaves it out.
    @ObservationIgnored public var onAddFriend: ((String) -> Void)?
    /// "Message @leo" for an author who is a friend: their conversation.
    @ObservationIgnored public var onMessageFriend: ((String) -> Void)?
    /// The conversation with an author who is a friend (by account id); nil for anyone else.
    @ObservationIgnored public var friendConversation: (String) -> String? = { _ in nil }
    /// Block @ana: the Messages block of the comment's author. True once the server has it; on
    /// false the shell has said why, and the author's comments stay.
    @ObservationIgnored public var onBlock: (SiteComment) async -> Bool = { _ in true }
    /// A commenter's card (the person card, as a scan or a link opens it): built from the
    /// comment's author id and username alone. Nil: usernames are not buttons.
    @ObservationIgnored public var makePerson: ((SiteComment) -> PassportFoundModel?)?
    /// One's own Passport, over the sheet: one's own username, and the tap while this phone sets
    /// up Messages.
    @ObservationIgnored public var onOpenPassport: (() -> Void)?
    /// The first answer is on screen: rows, the empty state, a failure or an off state.
    @ObservationIgnored public var onFirstShown: (() -> Void)?
    /// The sheet is gone.
    @ObservationIgnored public var onClosed: (() -> Void)?
    /// The friends the field may name (Messages' friend list); the sheet keeps the eligible
    /// ones (`SiteCommentMentions.eligible`). Call `friendsChanged()` when it changes.
    @ObservationIgnored public var mentionFriends: () -> [Friend] = { [] }
    /// The mention cards each friend got in the last 24 hours, a comment's own rows left out
    /// (`MessagesService.commentMentionCounts`).
    @ObservationIgnored public var mentionCounts: (_ accounts: [String], _ excluding: UUID?) async -> [String: Int] = { _, _ in [:] }
    /// This account's id: one's own mention opens one's own Passport. Nil: the
    /// handle decides.
    @ObservationIgnored public var ownAccountID: () -> String? = { nil }
    /// A comment Messages is still deleting (`MessagesService.commentsDeleting`): reads keep it
    /// hidden (design §2.2 step 5).
    @ObservationIgnored public var isDeleting: (UUID) -> Bool = { _ in false }
    /// Whether `account` (lowercased id) is blocked by this reader: rereads and page reads hide
    /// comments by blocked authors.
    @ObservationIgnored public var isBlocked: (String) -> Bool = { _ in false }

    @ObservationIgnored private let client: any SiteCommentsClient
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let tintHold: Duration
    @ObservationIgnored private var openAt: UUID?
    /// The comment the thread starts at when it comes back after a link (no tint, no request).
    @ObservationIgnored private var startAt: UUID?
    /// The next page of top-level comments.
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var spinner: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Everything on its way to or from the client, cancelled when the sheet closes.
    @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var isClosed = false
    /// Bumped by each read that replaces the thread: an answer for an older thread is dropped.
    @ObservationIgnored private var generation = 0
    /// Sub-threads with a page of replies on its way: one request per thread at a time.
    @ObservationIgnored private var loadingReplies: Set<UUID> = []
    @ObservationIgnored private var isLoadingMore = false
    /// Per comment: a like request on its way (one at a time) and the last state the server
    /// confirmed (what a failure goes back to).
    @ObservationIgnored private var likesInFlight: Set<UUID> = []
    @ObservationIgnored private var confirmedLikes: [UUID: (isLiked: Bool, count: Int)] = [:]
    /// User's desired like state while a like write is in flight so concurrent rereads merge
    /// without reversing a tap (Codex round 51, item 6).
    @ObservationIgnored private var desiredLikes: [UUID: Bool] = [:]
    /// Last settled like answer and its sequence number so an earlier-started read never
    /// overwrites a newer confirmed like (Codex round 51, item 6).
    @ObservationIgnored private var settledLikes: [UUID: (seq: Int, isLiked: Bool, count: Int)] = [:]
    /// The post that failed: Try Again with the same words sends the same id (the retry key), so
    /// a post whose answer was lost is never stored twice.
    @ObservationIgnored private var failedPost: (id: UUID, text: String, thread: UUID?, replyTo: String?, mentions: [CommentMentionOut])?
    /// The post on its way: its words (each name as `@handle`) go back to the draft if the sheet
    /// closes before the answer.
    @ObservationIgnored private var pendingText: String?
    /// Report… on a commenter's card: the comment's report sheet opens once the card has gone.
    @ObservationIgnored private var reportAfterCard: SiteComment?
    /// The comment field: made with the composer, kept for the sheet's life.
    @ObservationIgnored private var fieldStore: SiteCommentsField?
    /// `draft` is being set from the field: it is the field's already.
    @ObservationIgnored private var syncingDraft = false
    /// The last daily counts read (design §2.3), by account.
    @ObservationIgnored private var mentionCountsRead: [String: Int] = [:]
    @ObservationIgnored private var countsRead: Task<Void, Never>?
    /// Focus requests the field has taken (`focusRequests` is bumped for each new one).
    @ObservationIgnored private var focusTaken = 0
    /// A fixture's page: the tab's address does not replace it.
    @ObservationIgnored var pageIsFixed = false
    /// The comment a card opened at that Messages was still deleting: a refusal reads it again and
    /// puts it in.
    @ObservationIgnored private var deletingTarget: UUID?
    /// The first wait before that read is asked again (`FixedChoices.commentRestoreRetryFirst`;
    /// shorter in tests).
    @ObservationIgnored var restoreRetry = FixedChoices.commentRestoreRetryFirst
    private struct RereadIntent {
        var insertIfMissing = false
        var retryUntilAnswered = false
        var clearsGoneNotice = false
    }

    private struct WaitingReply {
        var reply: SiteComment
        var readAt: Int
        var retryUntilAnswered: Bool
        var clearsGoneNotice: Bool
        var openMarks: Bool?
    }

    private struct ReplyPaging {
        var pages = 0
        var version = 0
        var appliedRefresh = 0
    }

    /// Monotonic sequence number for reads (`load`, `loadMore`, `loadReplies`, `open`, `reread`):
    /// newest-started read wins per comment id.
    @ObservationIgnored private var readSeq = 0
    /// Highest `readSeq` started for (or page-read applied to) each comment id.
    @ObservationIgnored private var latestRead: [UUID: Int] = [:]
    /// OR of outstanding reread intents per comment id so superseding reads preserve restoration
    /// intent (Codex round 51, item 4).
    @ObservationIgnored private var rereadIntent: [UUID: RereadIntent] = [:]
    /// Replies whose read carried parent content older than the parent's newest read, waiting to
    /// be placed under the parent's newest answer (Codex round 51, item 5).
    @ObservationIgnored private var waitingReplies: [UUID: [UUID: WaitingReply]] = [:]
    /// Sequence number of the latest block or unblock: a page read begun before it rereads its
    /// returned comments so mentions and hidden authors converge.
    @ObservationIgnored private var lastBlockSeq = 0
    /// Sequence number of the latest unblock: a top-level load begun before it refreshes once it
    /// lands so newly unblocked authors appear (Codex round 51, item 2).
    @ObservationIgnored private var lastUnblockSeq = 0
    /// Loaded top-level page count, version and newest applied refresh sequence for unblock
    /// refreshes (Codex round 51, item 2).
    @ObservationIgnored private var loadedTopPages = 0
    @ObservationIgnored private var topPageVersion = 0
    @ObservationIgnored private var appliedTopRefresh = 0
    /// Per-thread reply paging counts and refresh watermarks for unblock refreshes (Codex round
    /// 51, item 2).
    @ObservationIgnored private var replyPaging: [UUID: ReplyPaging] = [:]
    /// Friends last seen blocked in `mentionFriends()` (nil until the first `friendsChanged()`),
    /// so direct `friendsChanged()` calls detect friend block/unblock transitions.
    @ObservationIgnored private var knownBlockedFriends: Set<String>?
    /// Comments hidden locally while a Delete is pending in this sheet or in Messages.
    @ObservationIgnored private var hiddenDeletes: Set<UUID> = []
    /// Active local `delete(_:)` attempts, keyed by comment id to a per-attempt token: cleared
    /// when a confirmation or refusal arrives so a late `.pending` answer never re-hides the row.
    @ObservationIgnored private var activeDeletes: [UUID: UUID] = [:]
    /// Refusals already handled via `deleteWithinWindow`'s direct `.notDeleted` answer so the
    /// duplicate `commentDeleteRefused` event does not repeat handling or drop restoration intent
    /// (Codex round 51, item 4).
    @ObservationIgnored private var handledDeleteRefusals: Set<UUID> = []
    /// Last location of a comment hidden by Delete (its thread root and index), so a refusal puts
    /// a root back in place and a reply's confirmation rereads its parent too.
    @ObservationIgnored private var hiddenPlace: [UUID: (root: UUID, index: Int)] = [:]

    /// - Parameters:
    ///   - openAt: the comment a Messages card named; the sheet opens at it.
    ///   - startAt: the comment a link was opened from; the thread comes back at it.
    ///   - draft: this host's draft, kept in memory while the app runs.
    public init(
        host: String, account: SiteCommentsAccount, client: any SiteCommentsClient, openAt: UUID? = nil, startAt: UUID? = nil,
        draft: String = "", tintHold: Duration = FixedChoices.commentSharedTintHold,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.host = host
        self.account = account
        self.client = client
        self.openAt = openAt
        self.startAt = startAt
        self.draftText = draft
        self.draftCount = draft.unicodeScalars.count
        self.tintHold = tintHold
        self.now = now
    }

    public var currentDate: Date { now() }

    /// The sheet closed: nothing on its way may change the thread, play a haptic or keep the
    /// model alive.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        // A kept draft holds no names: each is `@handle` again (design §1.6).
        if let fieldStore { setDraft(fieldStore.textWithHandles()) }
        // A post still on its way: its words are the draft again, so they are not lost if it
        // never arrived (if it did, sending them again answers "You already posted this.").
        if let pendingText, draft.isEmpty { draft = pendingText }
        countsRead?.cancel()
        pendingText = nil
        spinner?.cancel()
        toastTask?.cancel()
        work.values.forEach { $0.cancel() }
        work = [:]
        onClosed?()
        onClosed = nil
    }

    /// Runs `operation` until it ends or the sheet closes.
    private func run(_ operation: @escaping @MainActor () async -> Void) {
        guard !isClosed else { return }
        let id = UUID()
        work[id] = Task { [weak self] in
            await operation()
            self?.work[id] = nil
        }
    }

    /// In-flight `run(_:)` tasks (rereads, posts, likes, deletes), for tests to wait on
    /// completion without fixed sleeps.
    var outstandingWorkForTesting: Int { work.count }

    // MARK: What can act (one predicate per action: the buttons, the menu and VoiceOver)

    private var isSignedIn: Bool {
        if case .signedIn = account { true } else { false }
    }

    /// Reply and Like: signed out they lead to sign-in; signed in, while the thread takes writes.
    public var offersWriting: Bool {
        switch account {
        case .signedOut: true
        case .signedIn: !isReadOnly
        case .banned, .settingUp: false
        }
    }

    public func canReply(_ comment: SiteComment) -> Bool {
        offersWriting && comment.state == .visible && !comment.isPending
    }

    /// The heart shows where Like does, and on a comment this phone liked (Unlike, in every mode).
    public func showsHeart(_ comment: SiteComment) -> Bool {
        guard comment.state == .visible, !comment.isPending else { return false }
        return offersWriting || (comment.isLiked && isSignedIn)
    }

    /// Report: signed out (it leads to sign-in) and signed in, in every mode; never one's own.
    public func canReport(_ comment: SiteComment) -> Bool {
        guard comment.state == .visible, !comment.isOwn, !comment.isPending else { return false }
        switch account {
        case .banned, .settingUp: return false
        case .signedOut, .signedIn: return true
        }
    }

    public func canDelete(_ comment: SiteComment) -> Bool {
        comment.isOwn && isSignedIn && comment.state == .visible && !comment.isPending
    }

    public func canSendInMessages(_ comment: SiteComment) -> Bool {
        guard comment.state == .visible, !comment.isPending, case .signedIn(_, let hasConversations) = account else { return false }
        return hasConversations
    }

    /// Add or Message the author: signed in, someone else's visible comment with a username.
    public func canAddFriend(_ comment: SiteComment) -> Bool {
        isSignedIn && !comment.isOwn && comment.state == .visible && comment.handle != nil
            && (onAddFriend != nil || authorTap(comment) == .person)
    }

    /// Where a tap on `comment`'s username goes.
    public func authorTap(_ comment: SiteComment) -> SiteCommentAuthorTap {
        guard comment.state == .visible, !comment.isPending, comment.handle != nil, makePerson != nil else { return .none }
        switch account {
        case .banned: return .none
        case .signedOut: return comment.authorID == nil ? .none : .signIn
        case .settingUp: return onOpenPassport == nil ? .none : .setup
        case .signedIn:
            if comment.isOwn { return onOpenPassport == nil ? .none : .own }
            return comment.authorID == nil ? .none : .person
        }
    }

    /// The username was tapped (or the menu's Add @ana): the person, the way the rest of Plain
    /// opens a person. Nothing is sent: the card shows from this phone's own lists.
    public func openAuthor(_ comment: SiteComment) {
        let tap = authorTap(comment)
        guard tap != .none, person == nil, reporting == nil else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.commentsPerson, id: signposter.makeSignpostID())
        switch tap {
        case .none: return
        case .signIn:
            signposter.endInterval(Signposts.commentsPerson, interval, "signIn")
            onNeedsPassport(.person(comment.id))
        case .setup, .own:
            signposter.endInterval(Signposts.commentsPerson, interval, "\(tap == .own ? "own" : "setup", privacy: .public)")
            onOpenPassport?()
        case .person:
            guard let card = makePerson?(comment) else {
                signposter.endInterval(Signposts.commentsPerson, interval, "none")
                return
            }
            person = SiteCommentPerson(comment: comment, card: card, interval: interval)
        }
    }

    /// The card's first frame.
    func personShown(_ shown: SiteCommentPerson) {
        Signposts.signposter.endInterval(Signposts.commentsPerson, shown.interval, "card")
    }

    /// Report… on the card: it reports the comment the person was met through (Plain reports
    /// content, never a profile), on the comment's own report sheet, once the card is gone.
    func reportFromCard(_ shown: SiteCommentPerson) {
        reportAfterCard = shown.comment
        person = nil
    }

    /// Block on the card: the comment menu's Block, the same block. The card stays and turns to
    /// Unblock once Messages has it; the author's comments leave the thread under it. A block that
    /// did not go through says so on the card, where the person is looking.
    func blockFromCard(_ shown: SiteCommentPerson) {
        let comment = shown.comment
        guard let handle = comment.handle else { return }
        Task {
            guard await onBlock(comment) else {
                shown.card.say(String(localized: "Couldn't block @\(handle)."))
                return
            }
            guard !isClosed else { return }
            didBlock(comment)
        }
    }

    /// The card has gone (Done, a swipe, Report…): a report it asked for opens now.
    func personClosed() {
        person = nil
        guard let comment = reportAfterCard else { return }
        reportAfterCard = nil
        if canReport(comment) { report(comment) }
    }

    /// The author's conversation when they are a friend: the menu says Message instead of Add.
    public func conversation(withAuthorOf comment: SiteComment) -> String? {
        comment.authorID.flatMap(friendConversation)
    }

    public func canBlock(_ comment: SiteComment) -> Bool {
        isSignedIn && !comment.isOwn && comment.state == .visible && comment.handle != nil
    }

    // MARK: The account

    /// The account changed while the sheet is open (a sign-out elsewhere, a ban): what the
    /// composer's place holds follows it.
    public func accountChanged(_ account: SiteCommentsAccount) {
        guard account != self.account else { return }
        likesInFlight = []
        confirmedLikes = [:]
        desiredLikes = [:]
        settledLikes = [:]
        withAnimation(SiteCommentsMotion.quick) {
            self.account = account
            if !isSignedIn { replyTarget = nil }
            markOwn()
        }
        friendsChanged()
    }

    /// Whose comments are one's own follows the account: after a sign-in in the open sheet, the
    /// rows read earlier get Delete and lose Report; after a sign-out, the reverse. Handles are
    /// unique. Hearts are not known for rows read signed out: a tap answers with the truth.
    private func markOwn() {
        for index in threads.indices {
            threads[index].root = ownComment(threads[index].root)
            for reply in threads[index].replies.indices {
                threads[index].replies[reply] = ownComment(threads[index].replies[reply])
            }
        }
    }

    /// An answer said the thread or the account changed: the sheet takes the new state.
    private func apply(_ change: SiteCommentsChange, comment: UUID? = nil) {
        switch change {
        case .readOnly:
            withAnimation(SiteCommentsMotion.quick) {
                isReadOnly = true
                replyTarget = nil
            }
            friendsChanged()
        case .off:
            // The thread's own state wins over everything else in the sheet.
            run { [weak self] in await self?.load() }
        case .signedOut: accountChanged(.signedOut)
        case .banned:
            if case .banned = account { return }
            accountChanged(.banned(rule: nil))
        case .gone:
            if let comment { withAnimation(SiteCommentsMotion.reflow) { remove(comment) } }
            show(toast: SiteCommentsWording.gone)
        }
    }

    /// A link in `comment` was tapped.
    public func openLink(_ url: URL, in comment: SiteComment) {
        guard let (thread, _) = position(of: comment.id) else { return }
        Signposts.signposter.emitEvent(Signposts.commentsLink)
        onOpenLink(url, threads[thread].id)
    }

    /// The Passport screen closed signed in: the sheet is as it was, and what the tap asked for
    /// happens once (Like is done, Reply and the composer take the caret, Report opens).
    public func signedIn(as account: SiteCommentsAccount, resuming intent: SiteCommentsIntent?) {
        accountChanged(account)
        guard isSignedIn, let intent else { return }
        switch intent {
        case .comment: focusField()
        case .reply(let id): if let comment = comment(id) { reply(to: comment) }
        case .like(let id): if let comment = comment(id), !comment.isLiked { toggleLike(comment) }
        // One's own comment, now known as such, is not reported.
        case .report(let id): if let comment = comment(id), canReport(comment) { report(comment) }
        // One's own username, now known as such, opens one's own Passport.
        case .person(let id): if let comment = comment(id) { openAuthor(comment) }
        case .mention(let id, let account):
            if let comment = comment(id), let mention = comment.mentions.first(where: { $0.accountID == account }) {
                openMention(mention, in: comment)
            }
        }
    }

    // MARK: Reading

    public func load() async {
        guard !isClosed else { return }
        readSeq += 1
        let readAt = readSeq
        generation += 1
        let generation = generation
        phase = .loading
        moreFailed = false
        showsSpinner = false
        spinner?.cancel()
        spinner = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.commentsLoadingDelay)
            guard let self, !Task.isCancelled, self.phase == .loading else { return }
            withAnimation(SiteCommentsMotion.arrive) { self.showsSpinner = true }
        }
        let result: Result<SiteCommentsPage, SiteCommentsReadError>
        do {
            result = .success(try await client.read(host: host, cursor: nil))
        } catch {
            result = .failure(error)
        }
        spinner?.cancel()
        guard !isClosed, !Task.isCancelled, generation == self.generation else { return }
        show(result, readAt: readAt)
        if case .success = result, let openAt {
            self.openAt = nil
            await open(at: openAt)
        } else if case .success = result, let startAt {
            // Back from a link: the thread starts at the comment it was in, with no tint and no
            // word if that comment has gone meanwhile.
            await open(at: startAt, marks: false)
        }
        startAt = nil
        // A first page of which nothing shows here still has the rest of the thread behind it.
        if case .success = result, threads.isEmpty { loadMore() }
        onFirstShown?()
        onFirstShown = nil
    }

    /// The thread's own state: a later read can turn an open thread off (it wins over the list).
    public func show(_ result: Result<SiteCommentsPage, SiteCommentsReadError>) {
        readSeq += 1
        show(result, readAt: readSeq)
    }

    private func show(_ result: Result<SiteCommentsPage, SiteCommentsReadError>, readAt: Int) {
        let wasLoading = phase == .loading
        let next: SiteCommentsPhase
        switch result {
        case .success: next = .thread
        case .failure(.failed(let failure)): next = .failed(failure)
        case .failure(.off(let off)): next = .off(off)
        }
        generation += 1
        loadingReplies = []
        isLoadingMore = false
        replyPaging = [:]
        topPageVersion += 1
        if next != .thread {
            likesInFlight = []
            confirmedLikes = [:]
            desiredLikes = [:]
            settledLikes = [:]
            loadedTopPages = 0
            waitingReplies = [:]
        }
        var raced: Set<UUID> = [], racedMissing: Set<UUID> = []
        var reconcileIDs: [UUID] = [], acceptedIDs: [UUID] = []
        // From nothing the state fades in; from another state, the old one leaves first.
        withAnimation(wasLoading ? SiteCommentsMotion.arrive : SiteCommentsMotion.stateLeave) {
            showsSpinner = false
            phase = next
            if case .success(let page) = result {
                appliedTopRefresh = max(appliedTopRefresh, readAt)
                loadedTopPages = 1
                let previous = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let pageIDs = Set(page.comments.map(\.id))
                var builtIDs: Set<UUID> = []
                var built: [SiteCommentThread] = []
                for thread in threads where !pageIDs.contains(thread.id) && (thread.root.isPending || (latestRead[thread.id] ?? 0) > readAt) {
                    if builtIDs.insert(thread.id).inserted { built.append(thread) }
                }
                var seenPage: Set<UUID> = []
                for comment in page.comments where seenPage.insert(comment.id).inserted {
                    if let latest = latestRead[comment.id], readAt < latest {
                        if let existing = previous[comment.id] {
                            if builtIDs.insert(existing.id).inserted { built.append(existing) }
                        } else {
                            racedMissing.insert(comment.id)
                        }
                        continue
                    }
                    guard let accepted = acceptPageComment(comment, readAt: readAt, keepPlace: true, raced: &raced) else { continue }
                    rereadIntent[comment.id] = nil
                    reconcileIDs.append(accepted.id)
                    guard builtIDs.insert(accepted.id).inserted else { continue }
                    acceptedIDs.append(accepted.id)
                    var thread = SiteCommentThread(root: accepted)
                    if let pending = previous[comment.id]?.replies.filter(\.isPending), !pending.isEmpty {
                        thread.replies = pending
                        thread.posted = Set(pending.map(\.id))
                        thread.root.replyCount += pending.count
                        thread.isExpanded = true
                    }
                    built.append(thread)
                }
                threads = built
                hasMore = page.hasMore
                nextCursor = page.next
                isReadOnly = page.isReadOnly
                mentionsOn = page.mentionsOn
            } else {
                threads = []
                hasMore = false
                replyTarget = nil
                postFailure = nil
            }
        }
        for id in reconcileIDs { reconcileFailedPost(id) }
        for id in acceptedIDs {
            if let waiting = waitingReplies.removeValue(forKey: id) { attachWaitingReplies(waiting, to: id) }
        }
        friendsChanged()
        reread(raced)
        reread(racedMissing, insertIfMissing: true)
        if case .success = result, readAt < lastUnblockSeq { refreshLoadedPages() }
    }

    /// The last loaded comment is on screen: the next page, ranked within itself and appended,
    /// so nothing on screen moves. A page of which nothing shows here (every comment by a
    /// blocked account) is followed by the next, a few times at most.
    public func loadMore() {
        loadMore(emptyPagesLeft: 5)
    }

    private func loadMore(emptyPagesLeft: Int) {
        guard hasMore, !isLoadingMore, phase == .thread, let cursor = nextCursor else { return }
        isLoadingMore = true
        if moreFailed { withAnimation(SiteCommentsMotion.quick) { moreFailed = false } }
        readSeq += 1
        let readAt = readSeq
        let generation = generation
        run { [weak self] in
            guard let self else { return }
            let interval = Signposts.signposter.beginInterval(Signposts.commentsPage, id: Signposts.signposter.makeSignpostID())
            let result: Result<SiteCommentsPage, SiteCommentsReadError>
            do throws(SiteCommentsReadError) {
                result = .success(try await self.client.read(host: self.host, cursor: cursor))
            } catch {
                result = .failure(error)
            }
            Signposts.signposter.endInterval(Signposts.commentsPage, interval)
            guard !self.isClosed, generation == self.generation else { return }
            self.isLoadingMore = false
            switch result {
            case .failure(.off):
                // The thread turned off: that state wins over the comments already read.
                self.show(result)
            case .failure:
                // A failed page keeps `hasMore`: Try Again at the foot asks again.
                withAnimation(SiteCommentsMotion.quick) { self.moreFailed = true }
                UIAccessibility.post(notification: .announcement, argument: SiteCommentsWording.moreFailed)
            case .success(let page):
                var known = Set(self.threads.map(\.id))
                var new: [SiteComment] = [], raced: Set<UUID> = [], racedMissing: Set<UUID> = []
                for comment in page.comments where known.insert(comment.id).inserted {
                    if let latest = self.latestRead[comment.id], readAt < latest {
                        racedMissing.insert(comment.id)
                        continue
                    }
                    if let accepted = self.acceptPageComment(comment, readAt: readAt, keepPlace: true, raced: &raced) {
                        self.rereadIntent[comment.id] = nil
                        new.append(accepted)
                    }
                }
                let mentionsChanged = page.mentionsOn != self.mentionsOn
                let readOnlyChanged = page.isReadOnly != self.isReadOnly
                if mentionsChanged { self.mentionsOn = page.mentionsOn }
                withAnimation(SiteCommentsMotion.arrive) {
                    self.threads += new.map(SiteCommentThread.init)
                    self.hasMore = page.hasMore
                    self.nextCursor = page.next
                    self.loadedTopPages += 1
                    self.topPageVersion += 1
                    if readOnlyChanged {
                        self.isReadOnly = page.isReadOnly
                        if page.isReadOnly { self.replyTarget = nil }
                    }
                }
                for comment in new {
                    self.reconcileFailedPost(comment.id)
                    if let waiting = self.waitingReplies.removeValue(forKey: comment.id) {
                        self.attachWaitingReplies(waiting, to: comment.id)
                    }
                }
                // Strip eligibility depends on both `mentionsOn` and `isReadOnly`: refresh once
                // after both updates land (Codex round 45, item 5).
                if mentionsChanged || readOnlyChanged { self.friendsChanged() }
                self.reread(raced)
                self.reread(racedMissing, insertIfMissing: true)
                if new.isEmpty, emptyPagesLeft > 0 { self.loadMore(emptyPagesLeft: emptyPagesLeft - 1) }
            }
        }
    }

    /// Opens the thread at a shared comment: scrolled to, its ground tinted for a moment. A shared
    /// reply shows under its parent alone, with the rest of the sub-thread one tap above it. A
    /// comment that is gone leaves the thread at its top, with one line saying so.
    private func open(at id: UUID, marks: Bool = true) async {
        if let existing = position(of: id) {
            let found = existing.reply.map { threads[existing.thread].replies[$0] } ?? threads[existing.thread].root
            if found.state == .deleted {
                // A deleted placeholder on the first page is gone: show the notice without
                // highlighting or marking `openedAt`, and keep its replies (independent round 44,
                // item 2). When Messages is still deleting it, remember `deletingTarget` so a
                // refusal clears the gone notice and restores the comment (Codex round 48, item 4).
                if isPendingDelete(id) { deletingTarget = id }
                showsGoneNotice = marks
                return
            }
        } else {
            readSeq += 1
            let readAt = readSeq
            latestRead[id] = readAt
            let found: (comment: SiteComment, parent: SiteComment?)?
            do throws(SiteCommentsReadError) {
                found = try await client.one(id, host: host)
            } catch {
                guard !isClosed else { return }
                // The thread's own state wins; a lookup that only failed leaves the thread at its top.
                if case .off = error { show(.failure(error)) }
                return
            }
            guard !isClosed else { return }
            if latestRead[id] != readAt {
                if position(of: id) != nil {
                    markOpened(id: id, marks: marks)
                } else {
                    await open(at: id, marks: marks)
                }
                return
            }
            guard let found, found.comment.state != .deleted,
                  !isAuthorHidden(found.comment), found.parent.map({ !isAuthorHidden($0) }) ?? true
            else {
                showsGoneNotice = marks
                return
            }
            guard !isPendingDelete(found.comment.id) else {
                // Messages is still deleting it: gone for now, kept for a refusal, which puts it
                // where the card would have opened it.
                deletingTarget = found.comment.id
                hiddenDeletes.insert(found.comment.id)
                showsGoneNotice = marks
                return
            }
            // If a reply's parent is missing and a newer read of that parent has started or
            // finished, reread the parent before placing the thread so stale parent content is
            // never displayed (Codex round 51, item 5).
            if let parent = found.parent, !threads.contains(where: { $0.id == parent.id }),
               (latestRead[parent.id] ?? 0) > readAt {
                let item = applyingLikeState(to: ownComment(found.comment), readAt: readAt)
                waitingReplies[parent.id, default: [:]][item.id] = WaitingReply(
                    reply: item, readAt: readAt, retryUntilAnswered: false, clearsGoneNotice: false, openMarks: marks
                )
                reread([parent.id], insertIfMissing: true)
                return
            }
            place(found, readAt: readAt)
            if readAt < lastBlockSeq {
                var raced: Set<UUID> = [found.comment.id]
                if let parent = found.parent { raced.insert(parent.id) }
                reread(raced, insertIfMissing: false)
            }
        }
        markOpened(id: id, marks: marks)
    }

    private func markOpened(id: UUID, marks: Bool) {
        // A shared reply shows with its parent: the parent at the top, the reply right under it.
        if let (thread, reply) = position(of: id) { scroll(to: reply == nil ? id : threads[thread].id, atTop: true, reply: reply == nil ? nil : id) }
        guard marks else { return }
        openedAt = id
        highlighted = id
        run { [weak self, tintHold] in
            try? await Task.sleep(for: tintHold)
            guard let self, !self.isClosed else { return }
            // The row fades its own tint (`SiteCommentRow.arrived`).
            self.highlighted = nil
        }
    }

    /// A comment a card opened that was not on the first page goes to the top: a reply under its
    /// parent, alone, with the rest of the sub-thread one tap above it. Parent content older than
    /// the parent's newest read is never used (Codex round 51, item 5), and duplicate ids are
    /// never inserted (Codex round 51, item 3).
    private func place(_ found: (comment: SiteComment, parent: SiteComment?), readAt: Int? = nil) {
        let comment = applyingLikeState(to: ownComment(found.comment), readAt: readAt)
        if let parent = found.parent {
            // A parent Messages is still deleting shows as "Deleted comment" above the reply,
            // as a read shows it, and is kept for a refusal.
            let root: SiteComment
            if isPendingDelete(parent.id) {
                hiddenDeletes.insert(parent.id)
                root = Self.deletedPlaceholder(from: parent)
            } else {
                root = applyingLikeState(to: ownComment(parent), readAt: readAt)
            }
            let parentIsFresh = readAt.map { (latestRead[parent.id] ?? 0) <= $0 } ?? true
            if let readAt, parentIsFresh { latestRead[parent.id] = readAt }
            var thread: SiteCommentThread
            if let existing = threads.first(where: { $0.id == parent.id }) {
                thread = existing
                if parentIsFresh {
                    var updated = root
                    updated.replyCount += thread.replies.filter(\.isPending).count
                    thread.root = updated
                }
            } else {
                thread = SiteCommentThread(root: root)
            }
            if thread.didLoadReplies {
                if let existingReply = thread.replies.firstIndex(where: { $0.id == comment.id }) {
                    thread.replies[existingReply] = comment
                } else {
                    let at = thread.replies.firstIndex { $0.isPending || $0.created > comment.created } ?? thread.replies.count
                    thread.replies.insert(comment, at: at)
                }
            } else {
                let pending = thread.replies.filter { $0.isPending && $0.id != comment.id }
                thread.replies = [comment] + pending
                thread.earlierReplies = max(0, thread.root.replyCount - thread.replies.count)
            }
            thread.isExpanded = true
            threads.removeAll { $0.id == parent.id }
            threads.insert(thread, at: 0)
        } else if let existing = threads.firstIndex(where: { $0.id == comment.id }) {
            var thread = threads.remove(at: existing)
            var updated = comment
            updated.replyCount += thread.replies.filter(\.isPending).count
            thread.root = updated
            threads.insert(thread, at: 0)
        } else {
            threads.insert(SiteCommentThread(root: comment), at: 0)
        }
    }

    /// Opens or closes a sub-thread in place. The button answers at once; the first opening
    /// loads the first replies, which arrive under it.
    public func toggleReplies(of id: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        let opens = !threads[index].isExpanded
        withAnimation(SiteCommentsMotion.reflow) { threads[index].isExpanded = opens }
        if opens, !threads[index].didLoadReplies, threads[index].earlierReplies == 0 { loadReplies(of: id) }
    }

    public func moreReplies(of id: UUID) {
        loadReplies(of: id)
    }

    /// The next page of a sub-thread's replies (the first, or the whole sub-thread in the place of
    /// a lone shared reply). One request per sub-thread at a time; a reply already on screen is
    /// never added twice; replies posted here stay last.
    private func loadReplies(of id: UUID) {
        guard let thread = threads.first(where: { $0.id == id }), !loadingReplies.contains(id) else { return }
        loadingReplies.insert(id)
        let fromStart = thread.earlierReplies > 0 || !thread.didLoadReplies
        let cursor = fromStart ? nil : thread.cursor
        readSeq += 1
        let readAt = readSeq
        let generation = generation
        run { [weak self] in
            guard let self else { return }
            let result: Result<SiteCommentsPage, SiteCommentsActionError>
            let interval = Signposts.signposter.beginInterval(Signposts.commentsReplies, id: Signposts.signposter.makeSignpostID())
            do throws(SiteCommentsActionError) {
                result = .success(try await self.client.replies(to: id, host: self.host, cursor: cursor))
            } catch {
                result = .failure(error)
            }
            Signposts.signposter.endInterval(Signposts.commentsReplies, interval)
            guard !self.isClosed, generation == self.generation else { return }
            self.loadingReplies.remove(id)
            guard let index = self.threads.firstIndex(where: { $0.id == id }) else { return }
            switch result {
            case .success(let page):
                var paging = self.replyPaging[id] ?? ReplyPaging()
                if fromStart, readAt < paging.appliedRefresh { return }
                if fromStart {
                    paging.appliedRefresh = readAt
                    paging.pages = 1
                } else {
                    paging.pages += 1
                }
                paging.version += 1
                self.replyPaging[id] = paging
                var raced: Set<UUID> = [], racedMissing: Set<UUID> = []
                var reconcileIDs: [UUID] = []
                withAnimation(SiteCommentsMotion.reflow) {
                    self.mergeReplies(
                        page.comments, into: index, fromStart: fromStart, hasMore: page.hasMore, readAt: readAt,
                        raced: &raced, racedMissing: &racedMissing, reconcileIDs: &reconcileIDs
                    )
                    self.threads[index].hasMoreReplies = page.hasMore
                    self.threads[index].cursor = page.next
                    self.threads[index].didLoadReplies = true
                    self.threads[index].earlierReplies = 0
                }
                for replyID in reconcileIDs { self.reconcileFailedPost(replyID) }
                self.reread(raced)
                self.reread(racedMissing, insertIfMissing: true)
            case .failure(.changed(let change)):
                self.apply(change, comment: id)
            case .failure(let error):
                self.show(toast: Self.message(error, else: SiteCommentsWording.message(SiteCommentsLoadFailure.server)))
            }
        }
    }

    // MARK: The composer

    /// The counter counts what Post sends: every name as `@handle` (design §1.6, row 7a).
    public var charactersLeft: Int { FixedChoices.commentBodyLimit - draftCount }
    public var showsCounter: Bool { draftCount > FixedChoices.commentCounterFrom }
    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var hasText: Bool { !trimmedDraft.isEmpty }
    /// A limit holds Post until its wait has passed (the line under the field says how long).
    public var isLimited: Bool {
        if case .limited = postFailure { true } else { false }
    }
    public var canPost: Bool { hasText && charactersLeft >= 0 && !isPosting && !isLimited }

    /// The draft was edited: a line about the words that were refused no longer applies. A limit
    /// stays (it is about the account, not the words).
    public func draftChanged() {
        guard postFailure != nil, !isLimited, failedPost?.text != postedDraft.body else { return }
        withAnimation(SiteCommentsMotion.quick) { postFailure = nil }
    }


    /// Reply on a comment or a reply: the capsule names it, the field takes the caret.
    public func reply(to comment: SiteComment) {
        guard let handle = comment.handle, let (thread, _) = position(of: comment.id) else { return }
        guard isSignedIn else { return onNeedsPassport(.reply(comment.id)) }
        withAnimation(SiteCommentsMotion.quick) {
            replyTarget = (threads[thread].id, handle, comment.authorID)
            // A limit stays: it is about the account, not the comment answered.
            if !isLimited { postFailure = nil }
        }
        focusRequests += 1
    }

    /// Puts the caret in the field.
    public func focusField() {
        focusRequests += 1
    }

    public func cancelReply() {
        withAnimation(SiteCommentsMotion.quick) { replyTarget = nil }
    }

    public func signIn() {
        onNeedsPassport(.comment)
    }

    /// Posts the draft. The comment shows at once, faded, at the top of the list (its sub-thread
    /// for a reply); the field is empty and disabled until the server answers, so a failure that
    /// returns the text never overwrites a newer draft.
    public func post() {
        guard canPost, case .signedIn(let handle, _) = account else { return }
        let snapshot = fieldStore?.snapshot() ?? (text: draft, tokens: [])
        // The account that tapped Post: the post is sent only as it, however late it leaves.
        let poster = ownAccountID()?.lowercased()
        // Where it goes and the page it shows, as on screen at the tap: a wait below changes
        // neither (Cancel Reply, another Reply, or a closed sheet meanwhile).
        let destination = postDestination()
        let shownPage = showsPage ? page : nil
        guard mentionsOn, !snapshot.tokens.isEmpty else {
            return send(as: handle, account: poster, text: snapshot.text, tokens: [], to: destination, page: shownPage)
        }
        // The daily counts, read once more before the recipients freeze (design §2.3): a friend
        // at the limit becomes `@handle` first. The field is held meanwhile.
        let posted = SiteCommentMentions.posted(snapshot.text, tokens: snapshot.tokens)
        let accounts = Array(Set(snapshot.tokens.map(\.friend.accountID)))
        // Match the same post identity `send()` checks for `retried`, so a retry aimed at another
        // thread or reply target still counts the earlier reservation (Codex round 47, item 3).
        let own = failedPost.flatMap {
            $0.text == posted.body && $0.thread == destination.target?.thread
                && $0.replyTo == destination.replyToAccount && $0.mentions == posted.mentions ? $0.id : nil
        }
        let asker = accountKey
        isPosting = true
        // The post is the person's from the tap: the wait is not the sheet's work, so closing
        // the sheet meanwhile neither cancels it nor stops the post (it goes with nobody to show
        // its answer to). The model is held only until the counts are read.
        Task { @MainActor in
            let counts = await self.mentionCounts(accounts, own)
            // Another account (or none) since the tap: the draft was that account's, so nothing
            // is sent. The field still holds it, its names as the new account's friends allow.
            guard self.accountKey == asker else {
                self.isPosting = false
                return
            }
            self.mentionCountsRead.merge(counts) { _, new in new }
            self.isPosting = false
            let over = Set(accounts.filter { counts[$0, default: 0] >= FixedChoices.commentMentionsPerFriendPerDay })
            // Serialize the tapped snapshot on both paths so an over-limit name next to typed
            // words keeps its separating space instead of running into `@handleword`
            // (independent round 42, item 2).
            self.send(
                as: handle, account: poster, text: snapshot.text, tokens: snapshot.tokens, unnamed: over,
                to: destination, page: shownPage
            )
            guard !self.isClosed else { return }
            self.fieldStore?.unname(over)
            self.refreshFriends()
        }
    }

    /// Where a Post goes, read at the tap: the reply's thread and whom it answers.
    struct PostDestination {
        var target: (thread: UUID, handle: String, account: String?)?
        var replyTo: String?
        var replyToAccount: String?
    }

    private func postDestination() -> PostDestination {
        let target = replyTarget.flatMap { target in threads.contains { $0.id == target.thread } ? target : nil }
        // A reply to a reply names who it answers; a reply to the comment itself does not.
        var destination = PostDestination(target: target)
        if let target, let thread = threads.first(where: { $0.id == target.thread }), thread.root.handle != target.handle {
            destination.replyTo = target.handle
            destination.replyToAccount = target.account
        }
        return destination
    }

    /// The post itself: the words with every name as `@handle`, shown at once, faded.
    /// `unnamed`: friends whose names go as plain `@handle` (the daily limit, read at Post).
    /// `destination` and `shownPage`: read at the tap. The page goes only as shown then and,
    /// while the sheet is open, still shown now (a new address or layout meanwhile was never
    /// measured on screen), and never once the writer removed it (`pageRemoved`).
    private func send(
        as handle: String, account poster: String?, text raw: String, tokens: [CommentToken], unnamed: Set<String> = [],
        to destination: PostDestination, page shownPage: String?
    ) {
        // Turn over-limit friends into spaced plain `@handle` text once so the posted body and
        // any restored draft agree, letting an unchanged retry match `failedPost` (Codex round
        // 46, item 3).
        let draft = SiteCommentMentions.unnamedDraft(raw, tokens: tokens, unnamed: unnamed)
        let sent = SiteCommentMentions.posted(draft.text, tokens: draft.tokens)
        let text = sent.body
        guard !text.isEmpty, text.unicodeScalars.count <= FixedChoices.commentBodyLimit, !isLimited else {
            if !unnamed.isEmpty, !isClosed { setDraft(draft.text, tokens: draft.tokens) }
            return
        }
        let target = destination.target
        let (replyTo, replyToAccount) = (destination.replyTo, destination.replyToAccount)
        // The comment it answers left the sheet while Post waited: the reply goes nowhere else.
        // The words stay in the field; the sheet says the comment is gone.
        if let target, !isClosed, !threads.contains(where: { $0.id == target.thread }) {
            if !unnamed.isEmpty { setDraft(draft.text, tokens: draft.tokens) }
            withAnimation(SiteCommentsMotion.quick) { replyTarget = nil }
            apply(.gone)
            focusRequests += 1
            return
        }
        // The same words to the same place after a failure: the same comment, sent again.
        let retried = failedPost.flatMap {
            $0.text == text && $0.thread == target?.thread && $0.replyTo == replyToAccount && $0.mentions == sent.mentions ? $0.id : nil
        }
        failedPost = nil
        // What the friends are told (design §2.2 step 1): the names in the field, in order, and
        // the page only when the capsule showed it.
        var recipients: [String] = []
        for mention in sent.mentions where !recipients.contains(mention.accountID) { recipients.append(mention.accountID) }
        // Never send a page the writer removed while Post waited, on either path (Codex round 44,
        // item 1).
        let sentPage = pageRemoved ? nil : (isClosed ? shownPage : (showsPage && page == shownPage ? shownPage : nil))
        let mentioning = recipients.isEmpty ? nil : SiteCommentMentionPost(mentions: sent.mentions, recipients: recipients, page: sentPage)
        let shownMentions = sent.mentions.map { out in
            SiteCommentMention(
                accountID: out.accountID, handle: draft.tokens.first { $0.friend.accountID == out.accountID }?.friend.handle,
                start: out.start, length: out.length, name: out.name
            )
        }
        let pending = SiteComment(
            id: retried ?? client.makeID(), handle: handle, isOwn: true, replyTo: replyTo, body: text, created: now(), isPending: true,
            mentions: shownMentions
        )
        guard !isClosed else {
            // The sheet closed while Post waited on the daily counts: the post still goes, owned
            // by Messages from here (the engine's own task), with nothing on screen to update.
            // Its words stay the kept draft, as for any post still on its way at close.
            let (client, host, parent) = (client, host, target?.thread)
            Task {
                let interval = Signposts.signposter.beginInterval(Signposts.commentsPost, id: Signposts.signposter.makeSignpostID())
                _ = try? await client.post(pending, host: host, parent: parent, replyTo: replyToAccount, mentioning: mentioning, as: poster)
                Signposts.signposter.endInterval(Signposts.commentsPost, interval)
            }
            return
        }
        // Never insert a row whose id is already present; a retry of a comment already shown as
        // stored clears the retry draft without posting again (Codex round 51, item 3).
        if let existing = comment(pending.id), retried != nil, !existing.isPending {
            withAnimation(SiteCommentsMotion.quick) {
                setDraft("")
                replyTarget = nil
                postFailure = nil
                pageRemoved = false
            }
            scroll(to: pending.id, atTop: target == nil)
            return
        }
        withAnimation(SiteCommentsMotion.reflow) {
            if position(of: pending.id) == nil {
                if let target, let index = threads.firstIndex(where: { $0.id == target.thread }) {
                    threads[index].replies.append(pending)
                    threads[index].posted.insert(pending.id)
                    threads[index].root.replyCount += 1
                    threads[index].isExpanded = true
                } else {
                    threads.insert(SiteCommentThread(root: pending), at: 0)
                }
            }
            setDraft("")
            replyTarget = nil
            postFailure = nil
            isPosting = true
        }
        pendingText = text
        // A reply into a sub-thread not read yet: its earlier replies load above the new one.
        if let target, let thread = threads.first(where: { $0.id == target.thread }), !thread.didLoadReplies,
           thread.earlierReplies == 0, thread.root.replyCount > thread.posted.count {
            loadReplies(of: target.thread)
        }
        scroll(to: pending.id, atTop: target == nil)
        let asker = accountKey
        run { [weak self] in
            guard let self else { return }
            let result: Result<SiteComment, SiteCommentsPostFailure>
            let interval = Signposts.signposter.beginInterval(Signposts.commentsPost, id: Signposts.signposter.makeSignpostID())
            do throws(SiteCommentsPostFailure) {
                result = .success(try await self.client.post(
                    pending, host: self.host, parent: target?.thread, replyTo: replyToAccount, mentioning: mentioning, as: poster
                ))
            } catch {
                result = .failure(error)
            }
            Signposts.signposter.endInterval(Signposts.commentsPost, interval)
            guard !self.isClosed else { return }
            self.pendingText = nil
            switch result {
            case .success(let stored):
                withAnimation(SiteCommentsMotion.quick) {
                    if !self.hiddenDeletes.contains(pending.id), self.comment(pending.id)?.isPending == true {
                        self.update(pending.id) { $0 = self.ownComment(stored) }
                    }
                    // Posted as the account that tapped; another account (or none) since then
                    // sees it as someone else's, as `accountChanged` made the pending row
                    // (independent round 40, item 1).
                    if self.accountKey != asker { self.markOwn() }
                    self.isPosting = false
                    // The page left out was for that draft, whether or not it still named
                    // anyone at Post; the next one shows it again.
                    self.pageRemoved = false
                }
                Haptic.success.play()
                // The post's cards count against today's limit.
                if mentioning != nil { self.readCounts() }
                self.reread([pending.id], insertIfMissing: true)
            case .failure where self.accountKey != asker:
                // Another account (or none) since the tap, and the post was refused for it
                // (Messages sends a post only as the account that tapped): the words come back
                // as plain words, with no names of the old account's friends and no line; the
                // sheet already shows the new account.
                if let existing = self.comment(pending.id), !existing.isPending {
                    withAnimation(SiteCommentsMotion.quick) {
                        self.isPosting = false
                        self.pageRemoved = false
                    }
                    return
                }
                withAnimation(SiteCommentsMotion.reflow) {
                    if self.comment(pending.id)?.isPending == true { self.remove(pending.id) }
                    self.isPosting = false
                    self.setDraft(text)
                }
                self.reread([pending.id], insertIfMissing: true)
            case .failure(let failure):
                // A concurrent read already confirmed the comment is stored: keep it and do not
                // restore a retry draft (Codex round 51, item 3).
                if let existing = self.comment(pending.id), !existing.isPending {
                    withAnimation(SiteCommentsMotion.quick) {
                        self.isPosting = false
                        self.pageRemoved = false
                    }
                    return
                }
                self.failedPost = (pending.id, text, target?.thread, replyToAccount, sent.mentions)
                withAnimation(SiteCommentsMotion.reflow) {
                    if self.comment(pending.id)?.isPending == true { self.remove(pending.id) }
                    self.isPosting = false
                    // The draft comes back with its remaining names and over-limit friends as
                    // spaced `@handle` words so an unchanged retry matches `failedPost` (design
                    // §1.6; Codex round 46, item 3).
                    self.setDraft(draft.text, tokens: draft.tokens)
                    self.replyTarget = target
                    // A changed thread or account is shown in the composer's place, not as a line.
                    if case .changed = failure {} else { self.postFailure = failure }
                }
                Haptic.failed.play()
                if failure != .changed(.off) { self.reread([pending.id], insertIfMissing: true) }
                if case .changed(let change) = failure {
                    self.apply(change, comment: target?.thread)
                    return
                }
                self.focusRequests += 1
                if case .limited(let seconds) = failure {
                    let end = self.now().addingTimeInterval(TimeInterval(seconds))
                    self.limitEnds = end
                    self.endLimit(at: end)
                }
            }
        }
    }

    /// The limit's wait has passed: its line goes and Post is back.
    private func endLimit(at end: Date) {
        run { [weak self] in
            let wait = end.timeIntervalSince(self?.now() ?? Date())
            try? await Task.sleep(for: .seconds(max(0, wait)))
            // A later limit has its own end: only the latest one lifts the line.
            guard let self, !self.isClosed, !Task.isCancelled, self.isLimited, self.limitEnds == end else { return }
            withAnimation(SiteCommentsMotion.quick) { self.postFailure = nil }
        }
    }

    // MARK: A comment's actions

    /// Like or unlike: the heart answers at once. One request per comment at a time, so the
    /// server sees taps in the order they were made: a tap during a request is sent when that
    /// request has answered, if the heart then differs from the server's truth. A failure goes
    /// back to what the server last confirmed.
    public func toggleLike(_ comment: SiteComment) {
        guard isSignedIn else { return onNeedsPassport(.like(comment.id)) }
        guard let current = self.comment(comment.id) else { return }
        let id = current.id
        let liked = !(desiredLikes[id] ?? current.isLiked)
        if confirmedLikes[id] == nil { confirmedLikes[id] = (current.isLiked, current.likeCount) }
        desiredLikes[id] = liked
        Haptic.selection.play()
        withAnimation(SiteCommentsMotion.like) {
            update(id) {
                $0.isLiked = liked
                $0.likeCount = max(0, $0.likeCount + (liked ? 1 : -1))
            }
        }
        guard !likesInFlight.contains(id) else { return }
        sendLike(liked, comment: id)
    }

    private func sendLike(_ liked: Bool, comment id: UUID) {
        likesInFlight.insert(id)
        let asker = accountKey
        run { [weak self] in
            guard let self else { return }
            let result: Result<(isLiked: Bool, count: Int), SiteCommentsActionError>
            let interval = Signposts.signposter.beginInterval(Signposts.commentsLike, id: Signposts.signposter.makeSignpostID())
            do throws(SiteCommentsActionError) {
                result = .success(try await self.client.setLiked(liked, comment: id))
            } catch {
                result = .failure(error)
            }
            Signposts.signposter.endInterval(Signposts.commentsLike, interval)
            guard !self.isClosed, self.accountKey == asker, self.phase == .thread else { return }
            self.likesInFlight.remove(id)
            // The server's answer is the truth (the heart is this phone's memory).
            if case .success(let answer) = result {
                self.confirmedLikes[id] = answer
                self.readSeq += 1
                self.settledLikes[id] = (self.readSeq, answer.isLiked, answer.count)
            }
            guard let confirmed = self.confirmedLikes[id] else {
                self.desiredLikes[id] = nil
                return
            }
            // Compare against the separately tracked user intent so a concurrent reread never
            // reverses a single tap (Codex round 51, item 6).
            if case .success = result, let wanted = self.desiredLikes[id], wanted != confirmed.isLiked {
                return self.sendLike(wanted, comment: id)
            }
            self.confirmedLikes[id] = nil
            self.desiredLikes[id] = nil
            withAnimation(SiteCommentsMotion.like) {
                self.update(id) {
                    guard $0.state == .visible else { return }
                    $0.isLiked = confirmed.isLiked
                    $0.likeCount = confirmed.count
                }
            }
            switch result {
            case .success: break
            case .failure(.changed(.gone)):
                // A deleted root with surviving replies also answers 404 to Like: confirm via
                // reread instead of dropping its sub-thread (Codex round 51, item 1).
                if let index = self.threads.firstIndex(where: { $0.id == id }),
                   self.threads[index].root.replyCount > 0 || !self.threads[index].replies.isEmpty || self.threads[index].root.state == .deleted {
                    self.show(toast: SiteCommentsWording.gone)
                    self.reread([id])
                } else {
                    self.apply(.gone, comment: id)
                }
            case .failure(.changed(let change)): self.apply(change, comment: id)
            case .failure(let error): self.show(toast: Self.message(error, else: String(localized: "Couldn't like.")))
            }
        }
    }

    private func finishDelete(id: UUID, attempt: UUID, confirmed: Bool, parentID: UUID?) -> Bool {
        guard !isClosed, activeDeletes[id] == attempt else { return false }
        activeDeletes[id] = nil
        hiddenDeletes.remove(id)
        if confirmed {
            hiddenPlace[id] = nil
            reread(parentID.map { [id, $0] } ?? [id])
        }
        return true
    }

    /// Deletes one's own comment, with no confirmation (it affects one item). A reply, or a
    /// comment without replies, goes; a comment with replies stays as "Deleted comment". A
    /// failure rereads that comment from the server so it comes back as it stands now.
    public func delete(_ comment: SiteComment) {
        guard let place = position(of: comment.id) else { return }
        let id = comment.id
        let parentID = place.reply != nil ? threads[place.thread].id : nil
        Haptic.close.play()
        hideForDelete(id, at: place)
        hiddenDeletes.insert(id)
        handledDeleteRefusals.remove(id)
        let attempt = UUID()
        activeDeletes[id] = attempt
        let generation = generation
        let tappedAt = now()
        // The account that tapped Delete: Messages sends it only while that account is signed in.
        let account = ownAccountID()?.lowercased()
        let asker = accountKey
        run { [weak self] in
            guard let self else { return }
            // Within 2 minutes of the comment's own time Messages owns the delete and takes its
            // mention cards back (design §2.2 step 5, D5).
            var failure: SiteCommentsActionError?
            switch await self.client.deleteWithinWindow(id, host: self.host, tappedAt: tappedAt, as: account) {
            case .deleted:
                _ = self.finishDelete(id: id, attempt: attempt, confirmed: true, parentID: parentID)
                return
            case .pending:
                // An earlier confirmation or refusal already ended this attempt: honor it without
                // re-hiding the row (Codex round 50, item 4).
                return
            case .notDeleted(let error):
                // Messages tells every open sheet of a refusal, this one too: whichever comes
                // first puts the comment back, once, with one line (Codex round 51, item 4).
                guard self.finishDelete(id: id, attempt: attempt, confirmed: false, parentID: parentID) else { return }
                if error != .changed(.gone) { self.handledDeleteRefusals.insert(id) }
                failure = error
            case .outsideWindow:
                do throws(SiteCommentsActionError) {
                    try await self.client.delete(id)
                    _ = self.finishDelete(id: id, attempt: attempt, confirmed: true, parentID: parentID)
                    return
                } catch {
                    guard self.finishDelete(id: id, attempt: attempt, confirmed: false, parentID: parentID) else { return }
                    failure = error
                }
            }
            guard !self.isClosed, let failure else { return }
            // Already gone on the server: what the delete wanted.
            if failure == .changed(.gone) {
                self.hiddenPlace[id] = nil
                self.reread(parentID.map { [id, $0] } ?? [id])
                return
            }
            self.reread([id], insertIfMissing: true)
            guard generation == self.generation else { return }
            // Another account (or none) since the tap: the comment is still there, the sheet
            // already shows the new account, and the old one's answer changes nothing else.
            if self.accountKey != asker { return }
            if case .changed(let change) = failure { return self.apply(change) }
            self.show(toast: Self.message(failure, else: String(localized: "Couldn't delete.")))
        }
    }

    @ObservationIgnored private var eligibleFriends: [CommentFriend] = []

    public func report(_ comment: SiteComment) {
        guard isSignedIn else { return onNeedsPassport(.report(comment.id)) }
        reporting = comment
    }

    /// Sends the report. Once the server accepts it, the comment leaves the reporter's view, and
    /// the report sheet closes if it is still this comment's.
    public func sendReport(_ comment: SiteComment, category: SiteCommentReportCategory, note: String) async -> Bool {
        // Gone already: nothing was reported, and it leaves the reporter's view all the same.
        var wasGone = false
        do throws(SiteCommentsActionError) {
            try await client.report(comment.id, category: category, note: note)
        } catch .changed(.gone) {
            wasGone = true
        } catch {
            if case .changed(let change) = error, change != .gone {
                if reporting?.id == comment.id { reporting = nil }
                apply(change)
            }
            return false
        }
        guard !isClosed else { return true }
        if reporting?.id == comment.id { reporting = nil }
        Haptic.success.play()
        withAnimation(SiteCommentsMotion.reflow) { remove(comment.id) }
        // The comment left: say why, so it never reads as lost.
        show(toast: wasGone ? SiteCommentsWording.gone : SiteCommentsWording.reported)
        return true
    }

    /// Blocks the author (the Messages block): once the block has gone through, their comments
    /// and replies leave the view provisionally and every touched comment is reread from the store.
    /// A failed block hides nothing (the shell says it failed).
    public func block(_ comment: SiteComment) {
        guard comment.handle != nil else { return }
        Task {
            guard await onBlock(comment), !isClosed else { return }
            didBlock(comment)
        }
    }

    private func didBlock(_ comment: SiteComment) {
        let accounts: Set<String> = comment.authorID.map { [$0.lowercased()] } ?? []
        let touched = commentIDs(touching: accounts, handle: comment.handle)
        hideAuthor(of: comment)
        readSeq += 1
        lastBlockSeq = readSeq
        reread(touched, insertIfMissing: false)
    }

    private func hideAuthor(of comment: SiteComment) {
        guard let handle = comment.handle else { return }
        withAnimation(SiteCommentsMotion.reflow) {
            threads.removeAll { $0.root.handle == handle }
            for index in threads.indices {
                let before = threads[index].replies.count
                threads[index].replies.removeAll { $0.handle == handle }
                threads[index].root.replyCount = max(0, threads[index].root.replyCount - (before - threads[index].replies.count))
            }
            if let target = replyTarget, target.handle == handle || !threads.contains(where: { $0.id == target.thread }) {
                replyTarget = nil
            }
        }
    }

    public func copy(_ comment: SiteComment) {
        UIPasteboard.plain.string = comment.body
        Haptic.success.play()
    }

    // MARK: Comment mentions (docs/research/comment-mentions-design.md)

    /// The comment field, made with the composer and kept while the sheet is open.
    var field: SiteCommentsField {
        if let fieldStore { return fieldStore }
        let field = SiteCommentsField()
        fieldStore = field
        field.setText(draft)
        field.onChange = { [weak self] text in self?.fieldChanged(text) }
        field.onFocus = { [weak self] focused in self?.fieldFocusChanged(focused) }
        field.onReturn = { [weak self] in
            guard let self, self.canPost else { return }
            self.post()
        }
        field.onStrip = { [weak self] shown, height in
            guard let self else { return }
            withAnimation(Motion.prefersCrossfade ? Motion.crossfadeAnimation : Motion.content) { self.stripHeight = shown ? height : 0 }
        }
        refreshFriends()
        return field
    }

    /// The draft as Post would send it.
    private var postedDraft: SiteCommentMentions.Serialized {
        SiteCommentMentions.posted(draft, tokens: fieldStore?.tokens ?? [])
    }

    private func draftSetHere() {
        fieldStore?.setText(draft)
        recount()
    }

    /// The draft and its names, in the model and the field at once.
    private func setDraft(_ text: String, tokens: [CommentToken] = []) {
        syncingDraft = true
        draft = text
        syncingDraft = false
        fieldStore?.setText(text, tokens: tokens)
        recount()
    }

    private func fieldChanged(_ text: String) {
        syncingDraft = true
        draft = text
        syncingDraft = false
        recount()
        draftChanged()
    }

    private func fieldFocusChanged(_ focused: Bool) {
        isFieldFocused = focused
        // The daily counts are read as the field takes the caret (design §2.3).
        if focused { readCounts() }
    }

    /// The counter's count and whether the draft names anyone.
    private func recount() {
        let tokens = fieldStore?.tokens ?? []
        let count = SiteCommentMentions.counted(draft, tokens: tokens)
        if count != draftCount { draftCount = count }
        if draftHasMention == tokens.isEmpty {
            withAnimation(SiteCommentsMotion.quick) { draftHasMention = !tokens.isEmpty }
        }
    }

    /// A focus request not yet taken by the field: true once per request.
    func takeFocusRequest() -> Bool {
        guard focusTaken != focusRequests else { return false }
        focusTaken = focusRequests
        return true
    }

    /// The friends or the DMs changed (a block, a new friend, a card sent): the field's people
    /// follow, a name whose person is no longer eligible becomes `@handle` at once, and any
    /// blocked or unblocked accounts trigger a reread of every loaded comment that touches them.
    public func friendsChanged(blocksChanged: Set<String> = []) {
        refreshFriends()
        readCounts()
        let blockedNow = Set(mentionFriends().filter(\.isBlocked).map { $0.id.lowercased() })
        let unblockedFriends = knownBlockedFriends.map { $0.subtracting(blockedNow) } ?? []
        let friendBlockChanges = knownBlockedFriends.map { $0.symmetricDifference(blockedNow) } ?? []
        knownBlockedFriends = blockedNow
        let changed = Set(blocksChanged.map { $0.lowercased() }).union(friendBlockChanges)
        guard !changed.isEmpty else { return }
        readSeq += 1
        lastBlockSeq = readSeq
        let unblocked = unblockedFriends.union(changed.filter { !isBlocked($0) && !blockedNow.contains($0) })
        if !unblocked.isEmpty {
            lastUnblockSeq = readSeq
            if phase == .thread {
                // Hidden authors' rows left memory on block: refresh the loaded top-level pages
                // and every expanded or loaded reply list through newest-started-wins (Codex round
                // 51, item 2).
                refreshLoadedPages()
                for thread in threads where thread.didLoadReplies || (thread.isExpanded && thread.earlierReplies == 0) {
                    refreshReplies(of: thread.id)
                }
                let blockedChanged = changed.subtracting(unblocked)
                if !blockedChanged.isEmpty { reread(commentIDs(touching: blockedChanged), insertIfMissing: false) }
                let unexpandedReplies = Set(threads.filter { !$0.didLoadReplies && $0.earlierReplies > 0 }.flatMap(\.replies).filter {
                    !$0.isPending && (
                        ($0.authorID.map { changed.contains($0.lowercased()) } ?? false)
                        || $0.mentions.contains { changed.contains($0.accountID.lowercased()) }
                    )
                }.map(\.id))
                reread(unexpandedReplies, insertIfMissing: false)
            }
            return
        }
        reread(commentIDs(touching: changed), insertIfMissing: false)
    }

    private func refreshFriends() {
        guard let fieldStore else { return }
        let on = mentionsOn && isSignedIn && !isReadOnly
        let eligible = on ? SiteCommentMentions.eligible(mentionFriends(), me: ownAccountID()) : []
        eligibleFriends = eligible
        fieldStore.setFriends(eligible: eligible, offered: SiteCommentMentions.offered(eligible, counts: mentionCountsRead, taken: []))
        recount()
    }

    /// The daily counts, read off the main actor; the strip leaves out a friend at the limit.
    private func readCounts() {
        guard fieldStore != nil, !eligibleFriends.isEmpty, !isClosed else { return }
        let accounts = eligibleFriends.map(\.accountID)
        countsRead?.cancel()
        countsRead = Task { [weak self] in
            guard let self else { return }
            let counts = await self.mentionCounts(accounts, nil)
            guard !Task.isCancelled, !self.isClosed else { return }
            self.mentionCountsRead = counts
            self.refreshFriends()
        }
    }

    // The page capsule (design §2.1, D3).

    /// The capsule shows: the draft names someone, the page passes every rule and fits in 3
    /// lines, and the writer has not left it out. Post sends `page` only then.
    public var showsPage: Bool {
        guard draftHasMention, let page, !pageRemoved, isSignedIn, !isReadOnly, let pageLayout,
              let measure = pageMeasure, measure.fits, measure.page == page, measure.layout == pageLayout
        else { return false }
        return pageLayout.textSize == textSizeNow()
    }

    /// Where the page capsule is measured: the composer's inner width and the text size.
    public struct PageLayout: Equatable {
        public var width: CGFloat
        public var textSize: UIContentSizeCategory
        public init(width: CGFloat, textSize: UIContentSizeCategory) {
            self.width = width
            self.textSize = textSize
        }
    }

    private struct PageMeasure: Equatable {
        var page: String
        var layout: PageLayout
        var fits: Bool
    }

    /// The tab committed an address (or Reader opened its article): the capsule's string, cleaned
    /// and checked; a new one crossfades in.
    public func pageChanged(_ url: URL?, isPrivate: Bool) {
        guard !pageIsFixed else { return }
        setPage(SiteCommentMentions.page(for: url, host: host, isPrivate: isPrivate))
    }

    func setPage(_ new: String?) {
        guard new != page else { return }
        withAnimation(Motion.prefersCrossfade ? Motion.crossfadeAnimation : SiteCommentsMotion.quick) { page = new }
    }

    /// The capsule's `xmark`: no page for this draft.
    public func removePage() {
        guard !pageRemoved else { return }
        Signposts.signposter.emitEvent(Signposts.commentsMentionLeaveOutPage)
        withAnimation(SiteCommentsMotion.quick) { pageRemoved = true }
    }

    /// The composer laid out at `layout` (a new width or text size): any measure taken at
    /// another layout stops counting at once, before the composer measures again.
    func pageLayoutChanged(_ layout: PageLayout) {
        guard layout != pageLayout else { return }
        pageLayout = layout
    }

    /// The composer measured `measured` at `layout` (each change of the page, the width or the
    /// text size measures again, in the same update). A measure of another address, or at
    /// another layout, than the ones now held says nothing.
    func pageMeasured(fits: Bool, page measured: String, layout: PageLayout) {
        guard measured == page, layout == pageLayout else { return }
        let new = PageMeasure(page: measured, layout: layout, fits: fits)
        guard new != pageMeasure else { return }
        withAnimation(SiteCommentsMotion.quick) { pageMeasure = new }
    }

    // A mention in a comment (design §1.5).

    /// One's own mention: a tap opens one's own Passport.
    public func isOwnMention(_ mention: SiteCommentMention) -> Bool {
        if let own = ownAccountID() { return mention.accountID == own.lowercased() }
        guard case .signedIn(let handle, _) = account, let mentioned = mention.handle else { return false }
        return mentioned.lowercased() == handle.lowercased()
    }

    /// Where a tap on a mention goes: the author's username's rules.
    public func mentionTap(_ mention: SiteCommentMention, in comment: SiteComment) -> SiteCommentAuthorTap {
        guard comment.state == .visible, !comment.isPending, makePerson != nil else { return .none }
        switch account {
        case .banned: return .none
        case .signedOut: return .signIn
        case .settingUp: return onOpenPassport == nil ? .none : .setup
        case .signedIn:
            if isOwnMention(mention) { return onOpenPassport == nil ? .none : .own }
            return .person
        }
    }

    /// A mention was tapped: the person by their account and current username, never by the
    /// name the comment carries (that is the writer's words about them).
    public func openMention(_ mention: SiteCommentMention, in comment: SiteComment) {
        let tap = mentionTap(mention, in: comment)
        guard tap != .none, person == nil, reporting == nil else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.commentsPerson, id: signposter.makeSignpostID())
        switch tap {
        case .none: return
        case .signIn:
            signposter.endInterval(Signposts.commentsPerson, interval, "signIn")
            onNeedsPassport(.mention(comment.id, account: mention.accountID))
        case .setup, .own:
            signposter.endInterval(Signposts.commentsPerson, interval, "\(tap == .own ? "own" : "setup", privacy: .public)")
            onOpenPassport?()
        case .person:
            let ns = comment.body as NSString
            let words = NSMaxRange(mention.range) <= ns.length ? ns.substring(with: mention.range) : ""
            let handle = mention.handle ?? String(words.drop { $0 == "@" })
            let met = SiteComment(id: comment.id, authorID: mention.accountID, handle: handle, body: "", created: comment.created)
            guard let card = makePerson?(met) else {
                signposter.endInterval(Signposts.commentsPerson, interval, "none")
                return
            }
            person = SiteCommentPerson(comment: met, card: card, interval: interval, isMention: true)
        }
    }

    /// The account signed in, for work that belongs to it (a Post, a Remove My Name answer): its
    /// id (else its handle); nil signed out.
    private var accountKey: String? {
        if account == .signedOut { return nil }
        if let own = ownAccountID() { return own.lowercased() }
        if case .signedIn(let handle, _) = account { return "@" + handle.lowercased() }
        return nil
    }

    /// Remove My Name (design §1.4): in the menu of a visible comment that mentions this account.
    public func canRemoveMyName(_ comment: SiteComment) -> Bool {
        isSignedIn && comment.state == .visible && !comment.isPending && comment.mentions.contains { isOwnMention($0) }
    }

    /// Removes this account's mention from the comment, for good: its name turns back into the
    /// plain words `@handle` (the change is the answer). A failure says so, with OK. The answer
    /// belongs to the account that asked: once another account (or none) is signed in, it
    /// changes nothing in the sheet, neither the names nor a failure line.
    public func removeMyName(from comment: SiteComment) {
        guard canRemoveMyName(comment) else { return }
        let id = comment.id
        let asker = accountKey
        // The account that tapped: the request goes only while it is signed in.
        let account = ownAccountID()?.lowercased()
        // `MessagesEngine.removeMyName` owns the single `comments.mention.remove` signpost across
        // all three entry points (Codex round 48, item 5).
        run { [weak self] in
            guard let self else { return }
            var failed = false
            do throws(SiteCommentsActionError) {
                try await self.client.removeMyName(from: id, as: account)
            } catch {
                failed = true
            }
            guard !self.isClosed, self.accountKey == asker else { return }
            if failed {
                self.removeNameFailed = true
                return
            }
            let mine = Set(self.comment(id)?.mentions.filter { self.isOwnMention($0) } ?? [])
            withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) {
                self.update(id) { $0.mentions.removeAll(where: mine.contains) }
            }
            self.reread([id], insertIfMissing: false)
        }
    }

    /// A Remove My Name completed elsewhere (such as Passport or Messages) and reached this sheet
    /// (`MessagesService.readCommentNameRemovals`): drops that account's mention provisionally and
    /// rereads the comment from the store.
    public func nameRemoved(from id: UUID, account: String) {
        guard !isClosed else { return }
        let account = account.lowercased()
        if let existing = comment(id), existing.mentions.contains(where: { $0.accountID.lowercased() == account }) {
            withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) {
                update(id) { $0.mentions.removeAll { $0.accountID.lowercased() == account } }
            }
        }
        reread([id], insertIfMissing: false)
    }

    // MARK: Convergence reads and pending Deletes

    /// Re-reads each comment in `ids` from `client.one` and applies the answer only if no newer
    /// reread or page read started for that id meanwhile (newest-started wins per id). Outstanding
    /// restoration intent is OR'd per id so superseding reads keep it (Codex round 51, item 4).
    private func reread(
        _ ids: Set<UUID>, insertIfMissing: Bool = false, retryUntilAnswered: Bool = false, clearsGoneNotice: Bool = false
    ) {
        guard !isClosed, !ids.isEmpty else { return }
        for id in ids {
            readSeq += 1
            let seq = readSeq
            latestRead[id] = seq
            var intent = rereadIntent[id] ?? RereadIntent()
            intent.insertIfMissing = intent.insertIfMissing || insertIfMissing
            intent.retryUntilAnswered = intent.retryUntilAnswered || retryUntilAnswered
            intent.clearsGoneNotice = intent.clearsGoneNotice || clearsGoneNotice
            rereadIntent[id] = intent
            run { [weak self] in
                guard let self else { return }
                var wait = self.restoreRetry
                let found: (comment: SiteComment, parent: SiteComment?)?
                reading: while true {
                    do throws(SiteCommentsReadError) {
                        found = try await self.client.one(id, host: self.host)
                        break reading
                    } catch .off(let off) {
                        guard !self.isClosed, self.latestRead[id] == seq else { return }
                        let applied = self.rereadIntent.removeValue(forKey: id) ?? RereadIntent()
                        self.waitingReplies.removeValue(forKey: id)
                        if applied.clearsGoneNotice { self.showsGoneNotice = false }
                        self.show(.failure(.off(off)))
                        return
                    } catch {
                        guard !self.isClosed, self.latestRead[id] == seq else { return }
                        guard self.rereadIntent[id]?.retryUntilAnswered == true else {
                            self.rereadIntent.removeValue(forKey: id)
                            self.waitingReplies.removeValue(forKey: id)
                            return
                        }
                        do { try await Task.sleep(for: wait) } catch { return }
                        guard !self.isClosed, self.latestRead[id] == seq else { return }
                        wait = min(wait * 2, FixedChoices.commentRestoreRetryCap)
                    }
                }
                guard !self.isClosed, self.latestRead[id] == seq else { return }
                // Production `/one` answers nil for a deleted root even while it still has replies:
                // confirm with `replies` before dropping a thread that holds replies (Codex round
                // 51, item 1).
                if found == nil, let index = self.threads.firstIndex(where: { $0.id == id }),
                   !self.isAuthorHidden(self.threads[index].root),
                   self.threads[index].root.replyCount > 0 || !self.threads[index].replies.isEmpty || self.threads[index].root.state == .deleted {
                    await self.confirmDeletedRoot(id: id, seq: seq)
                    return
                }
                let applied = self.rereadIntent.removeValue(forKey: id) ?? RereadIntent()
                self.applyReread(
                    id: id, seq: seq, found: found,
                    insertIfMissing: applied.insertIfMissing,
                    retryUntilAnswered: applied.retryUntilAnswered,
                    clearsGoneNotice: applied.clearsGoneNotice
                )
            }
        }
    }

    /// Confirms whether a root for which `/one` answered nil still has surviving replies on the
    /// server (Codex round 51, item 1).
    private func confirmDeletedRoot(id: UUID, seq: Int) async {
        let result: Result<SiteCommentsPage, SiteCommentsActionError>
        do throws(SiteCommentsActionError) {
            result = .success(try await client.replies(to: id, host: host, cursor: nil))
        } catch {
            result = .failure(error)
        }
        guard !isClosed, latestRead[id] == seq else { return }
        let applied = rereadIntent.removeValue(forKey: id) ?? RereadIntent()
        let waiting = waitingReplies.removeValue(forKey: id)
        switch result {
        case .failure(.changed(.off)):
            if applied.clearsGoneNotice { showsGoneNotice = false }
            apply(.off)
        case .failure(.changed(.gone)):
            hiddenPlace[id] = nil
            if position(of: id) != nil { withAnimation(SiteCommentsMotion.reflow) { remove(id) } }
            requeueWaitingReplies(waiting, parentMissing: true)
        case .failure:
            // If the confirmation read fails, keep or show the deleted placeholder rather than
            // dropping surviving replies (Codex round 51, item 1).
            if let index = threads.firstIndex(where: { $0.id == id }) {
                if isAuthorHidden(threads[index].root) {
                    hiddenPlace[id] = nil
                    withAnimation(SiteCommentsMotion.reflow) { remove(id) }
                    requeueWaitingReplies(waiting, parentMissing: true)
                } else {
                    if threads[index].root.state != .deleted {
                        withAnimation(SiteCommentsMotion.inPlace) {
                            threads[index].root = Self.deletedPlaceholder(from: threads[index].root)
                        }
                    }
                    if let waiting, !waiting.isEmpty { attachWaitingReplies(waiting, to: id) }
                }
            }
        case .success(let page):
            guard !page.comments.isEmpty else {
                hiddenPlace[id] = nil
                if position(of: id) != nil { withAnimation(SiteCommentsMotion.reflow) { remove(id) } }
                requeueWaitingReplies(waiting, parentMissing: true)
                return
            }
            guard let index = threads.firstIndex(where: { $0.id == id }) else {
                requeueWaitingReplies(waiting, parentMissing: false)
                return
            }
            if isAuthorHidden(threads[index].root) {
                hiddenPlace[id] = nil
                withAnimation(SiteCommentsMotion.reflow) { remove(id) }
                requeueWaitingReplies(waiting, parentMissing: true)
                return
            }
            var raced: Set<UUID> = [], racedMissing: Set<UUID> = []
            var reconcileIDs: [UUID] = []
            withAnimation(SiteCommentsMotion.inPlace) {
                if threads[index].root.state != .deleted {
                    threads[index].root = Self.deletedPlaceholder(from: threads[index].root)
                }
                let pendingCount = threads[index].replies.filter(\.isPending).count
                threads[index].root.replyCount = page.hasMore
                    ? max(threads[index].root.replyCount, page.comments.count + pendingCount)
                    : page.comments.count + pendingCount
                if threads[index].didLoadReplies, !page.hasMore {
                    mergeReplies(
                        page.comments, into: index, fromStart: true, hasMore: false, readAt: seq,
                        raced: &raced, racedMissing: &racedMissing, reconcileIDs: &reconcileIDs
                    )
                }
            }
            for replyID in reconcileIDs { reconcileFailedPost(replyID) }
            if let waiting, !waiting.isEmpty { attachWaitingReplies(waiting, to: id) }
            reread(raced)
            reread(racedMissing, insertIfMissing: true)
        }
    }

    private func applyReread(
        id: UUID, seq: Int, found: (comment: SiteComment, parent: SiteComment?)?,
        insertIfMissing: Bool, retryUntilAnswered: Bool, clearsGoneNotice: Bool
    ) {
        guard let found else {
            hiddenPlace[id] = nil
            if position(of: id) != nil { withAnimation(SiteCommentsMotion.reflow) { remove(id) } }
            requeueWaitingReplies(waitingReplies.removeValue(forKey: id), parentMissing: false)
            return
        }
        guard !isAuthorHidden(found.comment), found.parent.map({ !isAuthorHidden($0) }) ?? true else {
            hiddenPlace[id] = nil
            if position(of: id) != nil { withAnimation(SiteCommentsMotion.reflow) { remove(id) } }
            requeueWaitingReplies(waitingReplies.removeValue(forKey: id), parentMissing: true)
            return
        }
        if hiddenDeletes.contains(id) {
            reconcileFailedPost(id)
            if let waiting = waitingReplies.removeValue(forKey: id), !waiting.isEmpty {
                if threads.firstIndex(where: { $0.id == id }) == nil {
                    withAnimation(SiteCommentsMotion.reflow) {
                        threads.insert(SiteCommentThread(root: Self.deletedPlaceholder(from: found.comment)), at: 0)
                    }
                }
                attachWaitingReplies(waiting, to: id)
                return
            }
            if let place = position(of: id), comment(id)?.state != .deleted { hideForDelete(id, at: place) }
            return
        }
        let placeIndex = hiddenPlace.removeValue(forKey: id)?.index
        let item = applyingLikeState(to: ownComment(found.comment), readAt: seq)
        if let parent = found.parent {
            guard item.state != .deleted else {
                if position(of: id) != nil { withAnimation(SiteCommentsMotion.reflow) { remove(id) } }
                return
            }
            if let (thread, reply) = position(of: id), let reply {
                withAnimation(SiteCommentsMotion.quick) {
                    if clearsGoneNotice { showsGoneNotice = false }
                    threads[thread].replies[reply] = item
                    updateParentRoot(parent, in: thread, seq: seq)
                }
            } else if insertIfMissing, position(of: id) == nil {
                if let index = threads.firstIndex(where: { $0.id == parent.id }) {
                    withAnimation(SiteCommentsMotion.reflow) {
                        if clearsGoneNotice { showsGoneNotice = false }
                        let at = threads[index].replies.firstIndex { $0.isPending || $0.created > item.created } ?? threads[index].replies.count
                        threads[index].replies.insert(item, at: at)
                        updateParentRoot(parent, in: index, seq: seq)
                        if !threads[index].didLoadReplies {
                            threads[index].earlierReplies = max(threads[index].earlierReplies, threads[index].root.replyCount - threads[index].replies.count, 0)
                        }
                        threads[index].isExpanded = true
                    }
                } else if (latestRead[parent.id] ?? 0) > seq {
                    // Parent is not loaded and has a newer read: fetch the parent's newest state
                    // before building the thread (Codex round 51, item 5).
                    waitingReplies[parent.id, default: [:]][id] = WaitingReply(
                        reply: item, readAt: seq, retryUntilAnswered: retryUntilAnswered,
                        clearsGoneNotice: clearsGoneNotice, openMarks: nil
                    )
                    reread([parent.id], insertIfMissing: true, retryUntilAnswered: retryUntilAnswered)
                } else {
                    withAnimation(SiteCommentsMotion.reflow) {
                        if clearsGoneNotice { showsGoneNotice = false }
                        place((item, parent), readAt: seq)
                    }
                }
            }
            reconcileFailedPost(id)
            return
        }
        if let index = threads.firstIndex(where: { $0.id == id }) {
            var updated = item
            updated.replyCount += threads[index].replies.filter(\.isPending).count
            if updated.state == .deleted, updated.replyCount == 0, threads[index].replies.isEmpty {
                withAnimation(SiteCommentsMotion.reflow) { remove(id) }
            } else {
                withAnimation(updated.state == .deleted ? SiteCommentsMotion.inPlace : SiteCommentsMotion.quick) {
                    if clearsGoneNotice, updated.state != .deleted { showsGoneNotice = false }
                    threads[index].root = updated
                }
            }
        } else if position(of: id) == nil, (item.state == .deleted && item.replyCount > 0) || (item.state != .deleted && insertIfMissing) {
            withAnimation(SiteCommentsMotion.reflow) {
                if clearsGoneNotice, item.state != .deleted { showsGoneNotice = false }
                threads.insert(SiteCommentThread(root: item), at: min(placeIndex ?? 0, threads.count))
            }
        }
        reconcileFailedPost(id)
        if let waiting = waitingReplies.removeValue(forKey: id) {
            attachWaitingReplies(waiting, to: id)
        }
    }

    /// Refreshes the loaded top-level pages (first page through the loaded cursor) after an
    /// unblock while preserving expanded sub-threads (Codex round 51, item 2).
    private func refreshLoadedPages() {
        guard !isClosed, phase == .thread else { return }
        readSeq += 1
        let readAt = readSeq
        let generation = generation
        let targetPages = max(1, loadedTopPages)
        let targetCursor = nextCursor
        let startVersion = topPageVersion
        run { [weak self] in
            guard let self else { return }
            var cursor: String? = nil
            var pages = 0
            var collected: [SiteComment] = []
            var lastPage: SiteCommentsPage?
            while true {
                let page: SiteCommentsPage
                do throws(SiteCommentsReadError) {
                    page = try await self.client.read(host: self.host, cursor: cursor)
                } catch .off(let off) {
                    guard !self.isClosed, generation == self.generation else { return }
                    self.show(.failure(.off(off)))
                    return
                } catch {
                    return
                }
                guard !self.isClosed, generation == self.generation, self.phase == .thread else { return }
                collected.append(contentsOf: page.comments)
                lastPage = page
                pages += 1
                guard let next = page.next, next != cursor else { break }
                if let targetCursor, next == targetCursor || pages >= targetPages { break }
                cursor = next
            }
            guard let lastPage, readAt >= self.appliedTopRefresh else { return }
            self.appliedTopRefresh = readAt
            var raced: Set<UUID> = [], racedMissing: Set<UUID> = []
            var reconcileIDs: [UUID] = [], acceptedIDs: [UUID] = []
            var mentionsChanged = false, readOnlyChanged = false
            withAnimation(SiteCommentsMotion.arrive) {
                let previous = Dictionary(self.threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var seen: Set<UUID> = []
                let unique = collected.filter { seen.insert($0.id).inserted }
                let collectedIDs = Set(unique.map(\.id))
                let lastOverlap = self.threads.lastIndex { collectedIDs.contains($0.id) }
                var keptFront: [SiteCommentThread] = [], keptBack: [SiteCommentThread] = []
                var builtIDs: Set<UUID> = []
                for (oldIndex, thread) in self.threads.enumerated() where !collectedIDs.contains(thread.id) {
                    let isOpenedOutside = lastPage.hasMore && self.openedAt.map { target in
                        thread.id == target || thread.replies.contains { $0.id == target }
                    } == true
                    guard thread.root.isPending || (self.latestRead[thread.id] ?? 0) > readAt || isOpenedOutside else { continue }
                    guard builtIDs.insert(thread.id).inserted else { continue }
                    if isOpenedOutside {
                        raced.insert(thread.id)
                        if let openedAt = self.openedAt, openedAt != thread.id { raced.insert(openedAt) }
                    }
                    if let lastOverlap, oldIndex > lastOverlap { keptBack.append(thread) } else { keptFront.append(thread) }
                }
                var built: [SiteCommentThread] = []
                for comment in unique {
                    if let latest = self.latestRead[comment.id], readAt < latest {
                        if let existing = previous[comment.id], builtIDs.insert(existing.id).inserted {
                            built.append(existing)
                        } else if !builtIDs.contains(comment.id) {
                            racedMissing.insert(comment.id)
                        }
                        continue
                    }
                    guard let accepted = self.acceptPageComment(comment, readAt: readAt, keepPlace: true, raced: &raced) else { continue }
                    self.rereadIntent[comment.id] = nil
                    reconcileIDs.append(accepted.id)
                    guard builtIDs.insert(accepted.id).inserted else { continue }
                    acceptedIDs.append(accepted.id)
                    if var existing = previous[comment.id] {
                        var root = accepted
                        root.replyCount += existing.replies.filter(\.isPending).count
                        existing.root = root
                        built.append(existing)
                    } else {
                        built.append(SiteCommentThread(root: accepted))
                    }
                }
                self.threads = keptFront + built + keptBack
                if self.topPageVersion == startVersion {
                    self.hasMore = lastPage.hasMore
                    self.nextCursor = lastPage.next
                    self.loadedTopPages = pages
                }
                mentionsChanged = lastPage.mentionsOn != self.mentionsOn
                readOnlyChanged = lastPage.isReadOnly != self.isReadOnly
                if mentionsChanged { self.mentionsOn = lastPage.mentionsOn }
                if readOnlyChanged {
                    self.isReadOnly = lastPage.isReadOnly
                    if lastPage.isReadOnly { self.replyTarget = nil }
                }
                if let target = self.replyTarget, !self.threads.contains(where: { $0.id == target.thread }) {
                    self.replyTarget = nil
                }
            }
            for id in reconcileIDs { self.reconcileFailedPost(id) }
            for id in acceptedIDs {
                if let waiting = self.waitingReplies.removeValue(forKey: id) { self.attachWaitingReplies(waiting, to: id) }
            }
            if mentionsChanged || readOnlyChanged { self.friendsChanged() }
            self.reread(raced)
            self.reread(racedMissing, insertIfMissing: true)
            if self.threads.isEmpty, self.hasMore { self.loadMore() }
        }
    }

    /// Refreshes one sub-thread's loaded reply pages after an unblock through newest-started-wins
    /// (Codex round 51, item 2).
    private func refreshReplies(of id: UUID) {
        guard !isClosed, phase == .thread, let thread = threads.first(where: { $0.id == id }) else { return }
        readSeq += 1
        let readAt = readSeq
        let generation = generation
        let paging = replyPaging[id] ?? ReplyPaging()
        let targetPages = max(1, paging.pages)
        let targetCursor = thread.cursor
        let startVersion = paging.version
        run { [weak self] in
            guard let self else { return }
            var cursor: String? = nil
            var pages = 0
            var collected: [SiteComment] = []
            var lastPage: SiteCommentsPage?
            while true {
                let page: SiteCommentsPage
                do throws(SiteCommentsActionError) {
                    page = try await self.client.replies(to: id, host: self.host, cursor: cursor)
                } catch .changed(let change) {
                    guard !self.isClosed, generation == self.generation else { return }
                    if change == .off { self.apply(.off) } else { self.apply(change, comment: id) }
                    return
                } catch {
                    return
                }
                guard !self.isClosed, generation == self.generation, self.phase == .thread else { return }
                collected.append(contentsOf: page.comments)
                lastPage = page
                pages += 1
                guard let next = page.next, next != cursor else { break }
                if let targetCursor, next == targetCursor || pages >= targetPages { break }
                cursor = next
            }
            guard let lastPage, let index = self.threads.firstIndex(where: { $0.id == id }) else { return }
            var currentPaging = self.replyPaging[id] ?? ReplyPaging()
            guard readAt >= currentPaging.appliedRefresh else { return }
            currentPaging.appliedRefresh = readAt
            var raced: Set<UUID> = [], racedMissing: Set<UUID> = []
            var reconcileIDs: [UUID] = []
            withAnimation(SiteCommentsMotion.reflow) {
                self.mergeReplies(
                    collected, into: index, fromStart: true, hasMore: lastPage.hasMore, readAt: readAt,
                    raced: &raced, racedMissing: &racedMissing, reconcileIDs: &reconcileIDs
                )
                if currentPaging.version == startVersion {
                    self.threads[index].hasMoreReplies = lastPage.hasMore
                    self.threads[index].cursor = lastPage.next
                    currentPaging.pages = pages
                }
                self.threads[index].didLoadReplies = true
                self.threads[index].earlierReplies = 0
            }
            self.replyPaging[id] = currentPaging
            for replyID in reconcileIDs { self.reconcileFailedPost(replyID) }
            self.reread(raced)
            self.reread(racedMissing, insertIfMissing: true)
        }
    }

    private func mergeReplies(
        _ incomingComments: [SiteComment], into index: Int, fromStart: Bool, hasMore: Bool, readAt: Int,
        raced: inout Set<UUID>, racedMissing: inout Set<UUID>, reconcileIDs: inout [UUID]
    ) {
        let thread = threads[index]
        let previous = Dictionary(thread.replies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let loaded = fromStart ? [] : thread.replies.filter { !thread.posted.contains($0.id) }
        var local = thread.replies.filter {
            thread.posted.contains($0.id) && (!fromStart || hasMore || $0.isPending || (latestRead[$0.id] ?? 0) > readAt)
        }
        if fromStart, !hasMore {
            threads[index].posted = Set(local.map(\.id))
        }
        var seen = Set(loaded.map(\.id))
        let pageIDs = Set(incomingComments.map(\.id))
        var incoming: [SiteComment] = []
        for reply in incomingComments where seen.insert(reply.id).inserted {
            if let existingLocal = local.first(where: { $0.id == reply.id }) {
                local.removeAll { $0.id == reply.id }
                threads[index].posted.remove(reply.id)
                if existingLocal.isPending || readAt < (latestRead[reply.id] ?? 0) {
                    incoming.append(existingLocal)
                    continue
                }
            }
            if let latest = latestRead[reply.id], readAt < latest {
                if let existing = previous[reply.id] { incoming.append(existing) } else { racedMissing.insert(reply.id) }
                continue
            }
            if let accepted = acceptPageComment(reply, readAt: readAt, keepPlace: false, raced: &raced) {
                rereadIntent[reply.id] = nil
                reconcileIDs.append(accepted.id)
                incoming.append(accepted)
            }
        }
        let shownIDs = Set(loaded.map(\.id)).union(incoming.map(\.id)).union(local.map(\.id))
        let kept = fromStart ? thread.replies.filter {
            !pageIDs.contains($0.id) && !shownIDs.contains($0.id) && ($0.isPending || (latestRead[$0.id] ?? 0) > readAt)
        } : []
        threads[index].replies = loaded + incoming + kept + local
    }

    private func attachWaitingReplies(_ waiting: [UUID: WaitingReply], to parentID: UUID) {
        guard !waiting.isEmpty else { return }
        for w in waiting.values.sorted(by: { $0.reply.created < $1.reply.created }) {
            guard latestRead[w.reply.id] == w.readAt, !hiddenDeletes.contains(w.reply.id), !isAuthorHidden(w.reply) else { continue }
            guard let index = threads.firstIndex(where: { $0.id == parentID }) else { return }
            let item = applyingLikeState(to: ownComment(w.reply), readAt: w.readAt)
            withAnimation(SiteCommentsMotion.reflow) {
                if w.clearsGoneNotice { showsGoneNotice = false }
                if let existingReply = threads[index].replies.firstIndex(where: { $0.id == item.id }) {
                    threads[index].replies[existingReply] = item
                } else {
                    let at = threads[index].replies.firstIndex { $0.isPending || $0.created > item.created } ?? threads[index].replies.count
                    threads[index].replies.insert(item, at: at)
                }
                if !threads[index].didLoadReplies {
                    threads[index].earlierReplies = max(threads[index].earlierReplies, threads[index].root.replyCount - threads[index].replies.count, 0)
                }
                threads[index].isExpanded = true
                if w.openMarks != nil, index != 0 {
                    let moved = threads.remove(at: index)
                    threads.insert(moved, at: 0)
                }
            }
            if let marks = w.openMarks { markOpened(id: item.id, marks: marks) }
            if w.readAt < lastBlockSeq { reread([item.id], insertIfMissing: false) }
        }
    }

    private func requeueWaitingReplies(_ waiting: [UUID: WaitingReply]?, parentMissing: Bool) {
        guard let waiting, !waiting.isEmpty else { return }
        for w in waiting.values where latestRead[w.reply.id] == w.readAt && !hiddenDeletes.contains(w.reply.id) {
            if parentMissing {
                if w.openMarks == true { showsGoneNotice = true }
                continue
            }
            // `/one` on a deleted root returns nil even when replies survive; re-reading the reply
            // fetches the reply paired with its deleted parent (Codex round 51, item 1 & item 5).
            if let marks = w.openMarks {
                run { [weak self] in await self?.open(at: w.reply.id, marks: marks) }
            } else {
                reread([w.reply.id], insertIfMissing: true, retryUntilAnswered: w.retryUntilAnswered, clearsGoneNotice: w.clearsGoneNotice)
            }
        }
    }

    /// Reconciles a failed Post with a recovery or page read that found its id already stored on
    /// the server: clears the failed state and the matching retry draft (Codex round 51, item 3).
    private func reconcileFailedPost(_ id: UUID) {
        guard let failed = failedPost, failed.id == id else { return }
        failedPost = nil
        let destination = postDestination()
        let current = postedDraft
        let matchesRetryDraft = current.body == failed.text
            && current.mentions == failed.mentions
            && destination.target?.thread == failed.thread
            && destination.replyToAccount == failed.replyTo
        withAnimation(SiteCommentsMotion.quick) {
            if !isLimited { postFailure = nil }
            if matchesRetryDraft {
                setDraft("")
                replyTarget = nil
                pageRemoved = false
            }
        }
    }

    /// Merges a read's comment with any in-flight user like intent or newer settled like answer
    /// (Codex round 51, item 6).
    private func applyingLikeState(to comment: SiteComment, readAt: Int?) -> SiteComment {
        guard comment.state == .visible else { return comment }
        var copy = comment
        if let wanted = desiredLikes[comment.id] {
            copy.isLiked = wanted
            if let shown = self.comment(comment.id) {
                copy.likeCount = shown.likeCount
            } else if let confirmed = confirmedLikes[comment.id] {
                let delta = (wanted ? 1 : 0) - (confirmed.isLiked ? 1 : 0)
                copy.likeCount = max(0, confirmed.count + delta)
            }
            return copy
        }
        if let settled = settledLikes[comment.id], let readAt {
            if readAt < settled.seq {
                copy.isLiked = settled.isLiked
                copy.likeCount = settled.count
            } else if readAt > settled.seq {
                settledLikes[comment.id] = nil
            }
        }
        return copy
    }

    private func acceptPageComment(_ comment: SiteComment, readAt: Int, keepPlace: Bool, raced: inout Set<UUID>) -> SiteComment? {
        latestRead[comment.id] = readAt
        guard !isAuthorHidden(comment) else { return nil }
        if isPendingDelete(comment.id) {
            hiddenDeletes.insert(comment.id)
            return keepPlace && comment.replyCount > 0 ? Self.deletedPlaceholder(from: comment) : nil
        }
        if readAt < lastBlockSeq { raced.insert(comment.id) }
        return applyingLikeState(to: ownComment(comment), readAt: readAt)
    }

    private func updateParentRoot(_ parent: SiteComment, in index: Int, seq: Int) {
        guard (latestRead[parent.id] ?? 0) <= seq else { return }
        latestRead[parent.id] = seq
        let pending = threads[index].replies.filter(\.isPending).count
        var root = hiddenDeletes.contains(parent.id)
            ? Self.deletedPlaceholder(from: parent)
            : applyingLikeState(to: ownComment(parent), readAt: seq)
        root.replyCount += pending
        threads[index].root = root
    }

    private func commentIDs(touching accounts: Set<String>, handle: String? = nil) -> Set<UUID> {
        var ids: Set<UUID> = []
        func matches(_ comment: SiteComment) -> Bool {
            guard !comment.isPending else { return false }
            if let handle, comment.handle == handle { return true }
            if let author = comment.authorID?.lowercased(), accounts.contains(author) { return true }
            return comment.mentions.contains { accounts.contains($0.accountID.lowercased()) }
        }
        for thread in threads {
            if matches(thread.root) { ids.insert(thread.root.id) }
            for reply in thread.replies where matches(reply) { ids.insert(reply.id) }
        }
        return ids
    }

    private func isAuthorHidden(_ comment: SiteComment) -> Bool {
        guard comment.state != .deleted, let author = comment.authorID?.lowercased() else { return false }
        if isBlocked(author) { return true }
        return mentionFriends().contains { $0.id.lowercased() == author && $0.isBlocked }
    }

    private func isPendingDelete(_ id: UUID) -> Bool {
        hiddenDeletes.contains(id) || isDeleting(id)
    }

    private func ownComment(_ comment: SiteComment) -> SiteComment {
        var comment = comment
        switch account {
        case .signedIn(let handle, _):
            if let own = ownAccountID()?.lowercased(), let author = comment.authorID?.lowercased() {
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

    private static func deletedPlaceholder(from comment: SiteComment) -> SiteComment {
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

    private func hideForDelete(_ id: UUID, at place: (thread: Int, reply: Int?)) {
        guard let stored = comment(id) else { return }
        if place.reply == nil, stored.replyCount > 0 || !threads[place.thread].replies.isEmpty {
            withAnimation(SiteCommentsMotion.inPlace) { threads[place.thread].root = Self.deletedPlaceholder(from: stored) }
        } else {
            hiddenPlace[id] = (threads[place.thread].id, place.thread)
            withAnimation(SiteCommentsMotion.reflow) { remove(id) }
        }
    }

    /// Messages' pending-delete set changed (`MessagesService.commentsDeleting`): hides any
    /// already-loaded row in `ids` locally while pending. Outcomes are never inferred from this
    /// set emptying; confirmations and refusals arrive on their own durable streams.
    public func deletingChanged(_ ids: Set<UUID>) {
        guard !isClosed else { return }
        for id in ids {
            guard let place = position(of: id), let stored = comment(id), stored.state != .deleted, !stored.isPending else { continue }
            hiddenDeletes.insert(id)
            hideForDelete(id, at: place)
        }
    }

    /// Messages' Delete was confirmed by the server (`MessagesService.readCommentDeleteConfirmations`):
    /// hides any still-loaded row provisionally and rereads the comment from the store.
    public func deleteConfirmed(_ id: UUID) {
        guard !isClosed else { return }
        hiddenDeletes.remove(id)
        activeDeletes[id] = nil
        handledDeleteRefusals.remove(id)
        if failedPost?.id == id { failedPost = nil }
        let saved = hiddenPlace.removeValue(forKey: id)
        if deletingTarget == id { deletingTarget = nil }
        var touched: Set<UUID> = [id]
        if let saved, saved.root != id { touched.insert(saved.root) }
        if let place = position(of: id) {
            if place.reply != nil { touched.insert(threads[place.thread].id) }
            if comment(id)?.state != .deleted { hideForDelete(id, at: place) }
        } else if saved == nil {
            for thread in threads where thread.root.state == .deleted { touched.insert(thread.id) }
        }
        reread(touched)
    }

    /// Messages' repeated Delete was refused (`MessagesService.readCommentDeleteRefusals`): rereads
    /// the comment from the store so it comes back as it stands now, showing "Couldn't delete."
    /// once if this sheet hid it or opened at it.
    @discardableResult public func deleteRefused(_ id: UUID) -> Bool {
        guard !isClosed else { return false }
        // Direct `.notDeleted` for this attempt already handled the refusal: only issue a
        // restoring reread without repeating the toast or dropping restoration intent (Codex round
        // 51, item 4).
        if handledDeleteRefusals.remove(id) != nil {
            reread([id], insertIfMissing: true)
            return false
        }
        let wasHidden = hiddenDeletes.remove(id) != nil
        let wasActive = activeDeletes.removeValue(forKey: id) != nil
        let isTarget = deletingTarget == id
        if isTarget { deletingTarget = nil }
        let shouldShow = wasHidden || wasActive || isTarget
        reread([id], insertIfMissing: shouldShow || phase == .loading, retryUntilAnswered: isTarget, clearsGoneNotice: isTarget)
        guard shouldShow else { return false }
        show(toast: String(localized: "Couldn't delete."))
        return true
    }

    // MARK: Pieces

    /// A failed action's one line: offline names itself, anything else is the action's own.
    private static func message(_ error: SiteCommentsActionError, else other: String) -> String {
        switch error {
        case .offline: SiteCommentsWording.message(SiteCommentsLoadFailure.offline)
        case .server, .changed: other
        }
    }

    private func position(of id: UUID) -> (thread: Int, reply: Int?)? {
        for (index, thread) in threads.enumerated() {
            if thread.id == id { return (index, nil) }
            if let reply = thread.replies.firstIndex(where: { $0.id == id }) { return (index, reply) }
        }
        return nil
    }

    /// The comment as the thread has it now.
    private func comment(_ id: UUID) -> SiteComment? {
        position(of: id).map { thread, reply in reply.map { threads[thread].replies[$0] } ?? threads[thread].root }
    }

    private func update(_ id: UUID, _ change: (inout SiteComment) -> Void) {
        guard let (thread, reply) = position(of: id) else { return }
        if let reply { change(&threads[thread].replies[reply]) } else { change(&threads[thread].root) }
    }

    private func remove(_ id: UUID) {
        guard let (thread, reply) = position(of: id) else { return }
        if let reply {
            threads[thread].replies.remove(at: reply)
            threads[thread].posted.remove(id)
            threads[thread].root.replyCount = max(0, threads[thread].root.replyCount - 1)
            if threads[thread].root.replyCount == 0 { threads[thread].isExpanded = false }
        } else {
            threads.remove(at: thread)
            if replyTarget?.thread == id { replyTarget = nil }
        }
    }

    /// Brings a comment into view.
    public func scroll(to id: UUID, atTop: Bool = false, reply: UUID? = nil) {
        scrollTarget = (id, atTop, (scrollTarget?.request ?? 0) + 1, reply)
    }

    /// One line over the list's foot for `FixedChoices.toastDuration`; a newer one replaces it.
    public func show(toast message: String) {
        guard !isClosed else { return }
        toastTask?.cancel()
        withAnimation(SiteCommentsMotion.quick) { toast = message }
        // Heard every time, the same line twice included, where it shows.
        AccessibilityNotification.Announcement(message).post()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.toastDuration)
            guard !Task.isCancelled else { return }
            withAnimation(SiteCommentsMotion.quick) { self?.toast = nil }
        }
    }
}
#endif
