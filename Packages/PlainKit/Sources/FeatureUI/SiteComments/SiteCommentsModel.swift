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
    /// Comments a Delete within the window took out, kept until Messages answers: a refusal puts
    /// one back where it was.
    /// `counted`: its thread's reply count went down for it (a Delete here), so a refusal puts it
    /// back up; a reply a read left out was never counted off.
    /// `startedAt` and `asker`: when the Delete or hide began and which account owned it, so a
    /// block that lands meanwhile still strips mentions before `putBack` restores the comment
    /// (Codex round 49, item 3).
    @ObservationIgnored private var deletingCopies: [UUID: (comment: SiteComment, thread: UUID, at: Int, keptPlace: Bool, counted: Bool, startedAt: Int, asker: String?)] = [:]
    /// The comment a card opened at that Messages was still deleting: a refusal reads it again and
    /// puts it in.
    @ObservationIgnored private var deletingTarget: UUID?
    /// The first wait before that read is asked again (`FixedChoices.commentRestoreRetryFirst`;
    /// shorter in tests).
    @ObservationIgnored var restoreRetry = FixedChoices.commentRestoreRetryFirst
    /// Refusals this sheet put back from Messages' word: its own Delete's answer then adds
    /// nothing (no second line).
    @ObservationIgnored private var refusalsShown: Set<UUID> = []
    /// Incremented whenever a read, post, or delete starts (first page, more, replies, refresh,
    /// one, post, delete): scopes delete tombstones, refusals, and blocked-mention filters to work
    /// begun at or before the event (Codex round 47, items 2 and 4; Codex round 48, item 3;
    /// independent round 45, item 1; Codex round 49, items 1 and 3).
    @ObservationIgnored private var readCounter = 0
    /// Comments whose Delete was confirmed in this sheet, mapped to the read counter at that moment
    /// so earlier in-flight reads never bring them back (Codex round 47, item 2; Codex round 49,
    /// item 2).
    @ObservationIgnored private var deletedAt: [UUID: Int] = [:]
    /// Comments whose Delete was refused in this sheet, mapped to the read counter at that moment
    /// so an in-flight read keeps the comment even before `commentsDeleting` empties (Codex round
    /// 49, item 1).
    @ObservationIgnored private var refusedAt: [UUID: Int] = [:]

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
        let asker = accountKey
        Task {
            guard await onBlock(comment) else {
                shown.card.say(String(localized: "Couldn't block @\(handle)."))
                return
            }
            guard !isClosed else { return }
            hideAuthor(of: comment, blockedBy: asker)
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
        var own: String?
        if case .signedIn(let handle, _) = account { own = handle }
        for index in threads.indices {
            threads[index].root.isOwn = own != nil && threads[index].root.handle == own
            if own == nil { threads[index].root.isLiked = false }
            for reply in threads[index].replies.indices {
                threads[index].replies[reply].isOwn = own != nil && threads[index].replies[reply].handle == own
                if own == nil { threads[index].replies[reply].isLiked = false }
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
        readCounter += 1
        let readAt = readCounter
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
        show(result, readAt: nil)
    }

    private func show(_ result: Result<SiteCommentsPage, SiteCommentsReadError>, readAt: Int?) {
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
        likesInFlight = []
        confirmedLikes = [:]
        // From nothing the state fades in; from another state, the old one leaves first.
        withAnimation(wasLoading ? SiteCommentsMotion.arrive : SiteCommentsMotion.stateLeave) {
            showsSpinner = false
            phase = next
            if case .success(let page) = result {
                threads = withoutDeleting(page.comments, readAt: readAt).map(SiteCommentThread.init)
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
        friendsChanged()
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
        readCounter += 1
        let readAt = readCounter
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
                let known = Set(self.threads.map(\.id))
                let new = self.withoutDeleting(page.comments, readAt: readAt).filter { !known.contains($0.id) }
                let mentionsChanged = page.mentionsOn != self.mentionsOn
                let readOnlyChanged = page.isReadOnly != self.isReadOnly
                if mentionsChanged { self.mentionsOn = page.mentionsOn }
                withAnimation(SiteCommentsMotion.arrive) {
                    self.threads += new.map(SiteCommentThread.init)
                    self.hasMore = page.hasMore
                    self.nextCursor = page.next
                    if readOnlyChanged {
                        self.isReadOnly = page.isReadOnly
                        if page.isReadOnly { self.replyTarget = nil }
                    }
                }
                // Strip eligibility depends on both `mentionsOn` and `isReadOnly`: refresh once
                // after both updates land (Codex round 45, item 5).
                if mentionsChanged || readOnlyChanged { self.friendsChanged() }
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
                if isDeleting(id) || deletingCopies[id] != nil {
                    deletingTarget = id
                }
                showsGoneNotice = marks
                return
            }
        } else {
            readCounter += 1
            let readAt = readCounter
            let found: (comment: SiteComment, parent: SiteComment?)?
            do throws(SiteCommentsReadError) {
                found = try await client.one(id, host: host).map { self.withoutRemovedName($0, readAt: readAt) }
            } catch {
                guard !isClosed else { return }
                // The thread's own state wins; a lookup that only failed leaves the thread at its top.
                if case .off = error { show(.failure(error)) }
                return
            }
            guard !isClosed else { return }
            guard let found else {
                showsGoneNotice = marks
                return
            }
            guard !isDeleted(found.comment.id, readAt: readAt), found.comment.state != .deleted else {
                showsGoneNotice = marks
                return
            }
            guard !(isDeleting(found.comment.id) && !isRefused(found.comment.id, readAt: readAt)) else {
                // Messages is still deleting it: gone for now, kept for a refusal, which puts it
                // where the card would have opened it.
                deletingTarget = found.comment.id
                showsGoneNotice = marks
                return
            }
            place(found, readAt: readAt)
        }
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
    /// parent, alone, with the rest of the sub-thread one tap above it.
    private func place(_ found: (comment: SiteComment, parent: SiteComment?), readAt: Int? = nil) {
        if let parent = found.parent {
            // A parent Messages is still deleting shows as "Deleted comment" above the reply,
            // as a read shows it, and is kept for a refusal.
            var thread = threads.first { $0.id == parent.id }
                ?? SiteCommentThread(root: withoutDeleting([parent], keepingPlace: true, readAt: readAt)[0])
            thread.replies = [found.comment]
            thread.isExpanded = true
            thread.earlierReplies = max(0, parent.replyCount - 1)
            threads.removeAll { $0.id == parent.id }
            threads.insert(thread, at: 0)
        } else {
            threads.insert(SiteCommentThread(root: found.comment), at: 0)
        }
    }

    /// The card's comment, refused a Delete after the sheet said it was gone: read again, so its
    /// parent shows as it is now, and added to what the sheet shows (replies loaded or being posted
    /// meanwhile stay).
    private func restoreTarget(_ id: UUID) async {
        var answer: (comment: SiteComment, parent: SiteComment?)?
        var readAt = readCounter
        var wait = restoreRetry
        reading: while true {
            readCounter += 1
            readAt = readCounter
            do throws(SiteCommentsReadError) {
                answer = try await client.one(id, host: host).map { self.withoutRemovedName($0, readAt: readAt) }
                break reading
            } catch {
                // An answer that the thread is off is final; any other means no answer yet. The
                // comment is still there, so the sheet asks again, less often each time.
                if case .off = error {
                    // The thread's own state wins: the off state alone, with no line.
                    guard !isClosed else { return }
                    showsGoneNotice = false
                    show(.failure(error))
                    return
                }
                do { try await Task.sleep(for: wait) } catch { return }
                guard !isClosed else { return }
                wait = min(wait * 2, FixedChoices.commentRestoreRetryCap)
            }
        }
        guard !isClosed, let found = answer, !isDeleted(id, readAt: readAt),
              !(isDeleting(id) && !isRefused(id, readAt: readAt)), found.comment.state != .deleted,
              position(of: id) == nil
        else { return }
        withAnimation(SiteCommentsMotion.reflow) {
            showsGoneNotice = false
            guard let parent = found.parent else {
                threads.insert(SiteCommentThread(root: found.comment), at: 0)
                return
            }
            if let index = threads.firstIndex(where: { $0.id == parent.id }) {
                let replies = threads[index].replies
                let at = replies.firstIndex { $0.isPending || $0.created > found.comment.created } ?? replies.count
                threads[index].replies.insert(found.comment, at: at)
                if !threads[index].didLoadReplies {
                    // Only replies posted here were shown: the rest are one tap above, as when a
                    // card opens at a reply.
                    let others = threads[index].root.replyCount - threads[index].posted.count - 1
                    threads[index].earlierReplies = max(threads[index].earlierReplies, others, 0)
                }
                threads[index].isExpanded = true
            } else {
                place(found, readAt: readAt)
            }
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
        readCounter += 1
        let readAt = readCounter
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
                withAnimation(SiteCommentsMotion.reflow) {
                    let thread = self.threads[index]
                    let local = thread.replies.filter { thread.posted.contains($0.id) }
                    let loaded = fromStart ? [] : thread.replies.filter { !thread.posted.contains($0.id) }
                    let known = Set((loaded + local).map(\.id))
                    let replies = self.withoutDeleting(page.comments, parent: id, readAt: readAt)
                    self.threads[index].replies = loaded + replies.filter { !known.contains($0.id) } + local
                    self.threads[index].hasMoreReplies = page.hasMore
                    self.threads[index].cursor = page.next
                    self.threads[index].didLoadReplies = true
                    self.threads[index].earlierReplies = 0
                }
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
        // Record this post's place in the model's event order so a block that lands while it is in
        // flight strips its mentions from the stored answer, while a post started after an unblock
        // keeps its mentions (Codex round 48, item 3; independent round 45, item 1).
        readCounter += 1
        let postAt = readCounter
        let snapshot = fieldStore?.snapshot() ?? (text: draft, tokens: [])
        // The account that tapped Post: the post is sent only as it, however late it leaves.
        let poster = ownAccountID()?.lowercased()
        // Where it goes and the page it shows, as on screen at the tap: a wait below changes
        // neither (Cancel Reply, another Reply, or a closed sheet meanwhile).
        let destination = postDestination()
        let shownPage = showsPage ? page : nil
        guard mentionsOn, !snapshot.tokens.isEmpty else {
            return send(as: handle, account: poster, text: snapshot.text, tokens: [], to: destination, page: shownPage, postAt: postAt)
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
                to: destination, page: shownPage, postAt: postAt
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
        to destination: PostDestination, page shownPage: String?, postAt: Int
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
        let pending = withoutRemovedName(
            SiteComment(
                id: retried ?? client.makeID(), handle: handle, isOwn: true, replyTo: replyTo, body: text, created: now(), isPending: true,
                mentions: shownMentions
            ),
            readAt: postAt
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
        withAnimation(SiteCommentsMotion.reflow) {
            if let target, let index = threads.firstIndex(where: { $0.id == target.thread }) {
                threads[index].replies.append(pending)
                threads[index].posted.insert(pending.id)
                threads[index].root.replyCount += 1
                threads[index].isExpanded = true
            } else {
                threads.insert(SiteCommentThread(root: pending), at: 0)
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
                // Strip mentions of accounts blocked at or after the post started so a delayed
                // answer never restores a blocked name, while a post started after an unblock
                // keeps its mentions (Codex round 48, item 3; independent round 45, item 1).
                let shown = self.accountKey == asker ? self.withoutRemovedName(stored, readAt: postAt) : stored
                withAnimation(SiteCommentsMotion.quick) {
                    self.update(pending.id) { $0 = shown }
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
            case .failure where self.accountKey != asker:
                // Another account (or none) since the tap, and the post was refused for it
                // (Messages sends a post only as the account that tapped): the words come back
                // as plain words, with no names of the old account's friends and no line; the
                // sheet already shows the new account.
                withAnimation(SiteCommentsMotion.reflow) {
                    self.remove(pending.id)
                    self.isPosting = false
                    self.setDraft(text)
                }
            case .failure(let failure):
                self.failedPost = (pending.id, text, target?.thread, replyToAccount, sent.mentions)
                withAnimation(SiteCommentsMotion.reflow) {
                    self.remove(pending.id)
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
        let liked = !current.isLiked
        if confirmedLikes[id] == nil { confirmedLikes[id] = (current.isLiked, current.likeCount) }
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
        let generation = generation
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
            guard !self.isClosed, generation == self.generation else { return }
            self.likesInFlight.remove(id)
            // The server's answer is the truth (the heart is this phone's memory).
            if case .success(let answer) = result { self.confirmedLikes[id] = answer }
            guard let confirmed = self.confirmedLikes[id] else { return }
            // Tapped again meanwhile: the heart's state now is what the server should hold.
            if case .success = result, let wanted = self.comment(id)?.isLiked, wanted != confirmed.isLiked {
                return self.sendLike(wanted, comment: id)
            }
            self.confirmedLikes[id] = nil
            withAnimation(SiteCommentsMotion.like) {
                self.update(id) {
                    $0.isLiked = confirmed.isLiked
                    $0.likeCount = confirmed.count
                }
            }
            switch result {
            case .success: break
            case .failure(.changed(let change)): self.apply(change, comment: id)
            case .failure(let error): self.show(toast: Self.message(error, else: String(localized: "Couldn't like.")))
            }
        }
    }

    /// Deletes one's own comment, with no confirmation (it affects one item). A reply, or a
    /// comment without replies, goes; a comment with replies stays as "Deleted comment". A
    /// failure puts back that one comment, where it was, and nothing else.
    public func delete(_ comment: SiteComment) {
        guard let (thread, reply) = position(of: comment.id) else { return }
        let stored = reply.map { threads[thread].replies[$0] } ?? threads[thread].root
        let removed = threads[thread]
        let root = removed.id
        let keepsPlace = reply == nil && stored.replyCount > 0
        Haptic.close.play()
        if keepsPlace {
            withAnimation(SiteCommentsMotion.inPlace) {
                threads[thread].root.state = .deleted
                threads[thread].root.handle = nil
                threads[thread].root.body = ""
                threads[thread].root.isOwn = false
            }
        } else {
            withAnimation(SiteCommentsMotion.reflow) { remove(comment.id) }
        }
        // Record this Delete's place in the event order so a block that lands while DELETE is in
        // flight strips that account's mention before a refusal or pending copy puts the comment
        // back (Codex round 49, item 3).
        readCounter += 1
        let deleteAt = readCounter
        // A new attempt: an earlier outcome in this sheet says nothing about it.
        deletedAt[comment.id] = nil
        refusedAt[comment.id] = nil
        refusalsShown.remove(comment.id)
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
            switch await self.client.deleteWithinWindow(comment.id, host: self.host, tappedAt: tappedAt, as: account) {
            case .deleted:
                self.refusedAt[comment.id] = nil
                self.deletedAt[comment.id] = self.readCounter
                self.deletingCopies[comment.id] = nil
                return
            case .pending:
                if self.isDeleted(comment.id, readAt: deleteAt) { return }
                if self.isRefused(comment.id, readAt: deleteAt) {
                    // A refusal arrived before this `.pending` answer: honor it right away and do
                    // not save a pending copy (Codex round 50, item 4).
                    self.deletingCopies[comment.id] = nil
                    if self.refusalsShown.remove(comment.id) != nil { return }
                    failure = .server
                } else {
                    // No definite answer: it stays hidden while Messages repeats the delete; a
                    // refusal later puts it back (`deleteRefused`). Filter before saving so a block
                    // that landed while DELETE was in flight never survives in the copy (Codex round
                    // 49, item 3).
                    let copy = self.withoutRemovedName(stored, readAt: self.accountKey == asker ? deleteAt : nil)
                    self.deletingCopies[comment.id] = (copy, root, reply ?? thread, keepsPlace, true, deleteAt, asker)
                    return
                }
            case .notDeleted(let error):
                // Messages tells every open sheet of a refusal, this one too: whichever comes
                // first puts the comment back, once, with one line.
                self.deletedAt[comment.id] = nil
                self.refusedAt[comment.id] = self.readCounter
                self.deletingCopies[comment.id] = nil
                if self.refusalsShown.remove(comment.id) != nil { return }
                failure = error
            case .outsideWindow:
                do throws(SiteCommentsActionError) {
                    try await self.client.delete(comment.id)
                    self.refusedAt[comment.id] = nil
                    self.deletedAt[comment.id] = self.readCounter
                } catch {
                    failure = error
                }
            }
            guard !self.isClosed, generation == self.generation, let failure else { return }
            // Already gone on the server: what the delete wanted.
            if failure == .changed(.gone) {
                self.deletedAt[comment.id] = self.readCounter
                return
            }
            self.putBack(
                stored, removed: removed, root: root, at: reply ?? thread, isReply: reply != nil,
                keptPlace: keepsPlace, readAt: self.accountKey == asker ? deleteAt : nil
            )
            // Another account (or none) since the tap: the comment is still there, the sheet
            // already shows the new account, and the old one's answer changes nothing else.
            if self.accountKey != asker { return self.markOwn() }
            if case .changed(let change) = failure { return self.apply(change) }
            self.show(toast: Self.message(failure, else: String(localized: "Couldn't delete.")))
        }
    }

    @ObservationIgnored private var eligibleFriends: [CommentFriend] = []

    /// A deleted comment that is still there comes back where it was, and nothing else changes.
    private func putBack(
        _ stored: SiteComment, removed: SiteCommentThread?, root: UUID, at place: Int, isReply: Bool,
        keptPlace: Bool, counted: Bool = true, readAt: Int? = nil
    ) {
        let stored = withoutRemovedName(stored, readAt: readAt)
        withAnimation(keptPlace ? SiteCommentsMotion.inPlace : SiteCommentsMotion.reflow) {
            if let index = self.threads.firstIndex(where: { $0.id == root }) {
                if isReply {
                    // A page of replies that arrived meanwhile may hold it already.
                    if !self.threads[index].replies.contains(where: { $0.id == stored.id }) {
                        self.threads[index].replies.insert(stored, at: min(place, self.threads[index].replies.count))
                        if counted { self.threads[index].root.replyCount += 1 }
                    }
                } else {
                    // "Deleted comment" turns back into the comment; its sub-thread as it is now.
                    let replyCount = self.threads[index].root.replyCount
                    self.threads[index].root = stored
                    self.threads[index].root.replyCount = replyCount
                }
            } else if !isReply {
                var thread = removed ?? SiteCommentThread(root: stored)
                thread.root = stored
                self.threads.insert(thread, at: min(place, self.threads.count))
            }
        }
    }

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
    /// and replies leave the view, and their mentions leave the signed-in account's own loaded
    /// comments (independent round 43, item 4). A failed block hides nothing (the shell says it
    /// failed).
    public func block(_ comment: SiteComment) {
        guard comment.handle != nil else { return }
        let asker = accountKey
        Task {
            guard await onBlock(comment), !isClosed else { return }
            hideAuthor(of: comment, blockedBy: asker)
        }
    }

    private func hideAuthor(of comment: SiteComment, blockedBy asker: String?) {
        guard let handle = comment.handle else { return }
        let blocked = comment.authorID?.lowercased()
        if let blocked, let asker { blockedMentions[asker, default: [:]][blocked] = readCounter }
        let stripMentions = blocked != nil && asker != nil && accountKey == asker
        withAnimation(SiteCommentsMotion.reflow) {
            threads.removeAll { $0.root.handle == handle }
            for index in threads.indices {
                let before = threads[index].replies.count
                threads[index].replies.removeAll { $0.handle == handle }
                threads[index].root.replyCount = max(0, threads[index].root.replyCount - (before - threads[index].replies.count))
                if stripMentions, let blocked {
                    // The server already deleted mentions of the blocked account from the
                    // blocker's own comments; strip them from loaded rows too (independent round
                    // 43, item 4).
                    if isOwnComment(threads[index].root) {
                        threads[index].root.mentions.removeAll { $0.accountID.lowercased() == blocked }
                    }
                    for reply in threads[index].replies.indices where isOwnComment(threads[index].replies[reply]) {
                        threads[index].replies[reply].mentions.removeAll { $0.accountID.lowercased() == blocked }
                    }
                }
            }
            if stripMentions, let blocked {
                for (id, var copy) in deletingCopies where isOwnComment(copy.comment) {
                    copy.comment.mentions.removeAll { $0.accountID.lowercased() == blocked }
                    deletingCopies[id] = copy
                }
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
    /// follow, and a name whose person is no longer eligible becomes `@handle` at once.
    public func friendsChanged() {
        refreshFriends()
        readCounts()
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
            // Kept while the sheet lives, by the comment and the account whose name went: a read
            // that left before the removal and comes back after it never shows that name again,
            // whoever reads by then (independent round 34; Codex round 38, item 2).
            for mention in mine { self.namesRemoved.insert(Self.removedKey(id, mention.accountID)) }
            if let account { self.namesRemoved.insert(Self.removedKey(id, account)) }
            withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) {
                self.update(id) { $0.mentions.removeAll(where: mine.contains) }
            }
        }
    }

    /// A Remove My Name completed elsewhere (such as Passport or Messages) and reached this sheet
    /// (`MessagesService.readCommentNameRemovals`): drops that account's mention from the row so
    /// it shows as plain `@handle` words and no longer offers Remove My Name, and remembers it so
    /// an earlier in-flight read never brings it back (independent round 45, item 2).
    public func nameRemoved(from id: UUID, account: String) {
        guard !isClosed else { return }
        let account = account.lowercased()
        namesRemoved.insert(Self.removedKey(id, account))
        guard let existing = comment(id), existing.mentions.contains(where: { $0.accountID.lowercased() == account }) else { return }
        withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) {
            update(id) { $0.mentions.removeAll { $0.accountID.lowercased() == account } }
        }
    }

    /// The names removed (Remove My Name answered here or delivered from Passport/Messages): the
    /// comment and the account whose name it was, lowercased.
    @ObservationIgnored private var namesRemoved: Set<String> = []
    /// Accounts blocked since this sheet opened, keyed by the blocking account's `accountKey` and
    /// the `readCounter` when the block landed: reads and posts started at or before that count
    /// strip those mentions from that account's own comments, while later reads and posts keep new
    /// mentions after an unblock (independent round 43, item 4; Codex round 47, item 4; Codex
    /// round 48, item 3; independent round 45, item 1).
    @ObservationIgnored private var blockedMentions: [String: [String: Int]] = [:]

    /// Whether `comment` belongs to the signed-in account now.
    private func isOwnComment(_ comment: SiteComment) -> Bool {
        guard case .signedIn(let handle, _) = account else { return false }
        if let own = ownAccountID()?.lowercased(), let author = comment.authorID?.lowercased() {
            return author == own
        }
        if comment.isOwn { return true }
        return comment.handle?.lowercased() == handle.lowercased()
    }

    private static func removedKey(_ comment: UUID, _ account: String) -> String {
        comment.uuidString.lowercased() + "|" + account.lowercased()
    }

    /// A comment as a read, post, or restored Delete gives it, without any name removed from it in
    /// this sheet or any mention of an account blocked at or after `readAt` on the signed-in
    /// account's own comments (independent round 43, item 4; Codex round 47, item 4; Codex round
    /// 48, item 3; independent round 45, item 1; Codex round 49, item 3). Nil `readAt` skips
    /// `blockedMentions`.
    private func withoutRemovedName(_ comment: SiteComment, readAt: Int? = nil) -> SiteComment {
        let blocked: [String: Int] = readAt == nil ? [:] : (accountKey.flatMap { blockedMentions[$0] } ?? [:])
        let filterBlocked = !blocked.isEmpty && isOwnComment(comment)
        guard !namesRemoved.isEmpty || filterBlocked else { return comment }
        var comment = comment
        let id = comment.id, removed = namesRemoved
        comment.mentions.removeAll { mention in
            if removed.contains(Self.removedKey(id, mention.accountID)) { return true }
            guard filterBlocked, let readAt, let blockedAt = blocked[mention.accountID.lowercased()] else { return false }
            return readAt <= blockedAt
        }
        return comment
    }

    private func withoutRemovedName(
        _ found: (comment: SiteComment, parent: SiteComment?), readAt: Int? = nil
    ) -> (comment: SiteComment, parent: SiteComment?) {
        (withoutRemovedName(found.comment, readAt: readAt), found.parent.map { withoutRemovedName($0, readAt: readAt) })
    }

    // A Delete Messages is still running (design §2.2 step 5).

    /// Whether `id` finished deleting at or after the read that started at `readAt` (Codex round
    /// 47, item 2; Codex round 49, item 2).
    private func isDeleted(_ id: UUID, readAt: Int?) -> Bool {
        guard let readAt, let at = deletedAt[id] else { return false }
        return readAt <= at
    }

    /// Whether `id`'s Delete was refused at or after the work that started at `readAt` (Codex
    /// round 49, item 1).
    private func isRefused(_ id: UUID, readAt: Int?) -> Bool {
        guard let readAt, let at = refusedAt[id] else { return false }
        return readAt <= at
    }

    /// The comments a read lists, without those Messages is still deleting or confirmed deleted
    /// at or after `readAt`: a top-level one with replies stays as "Deleted comment", as a Delete
    /// leaves it. Pending ones are kept for a refusal.
    /// `keepingPlace`: a top-level one keeps its place even when the read counts no replies (a
    /// shared reply's parent, which has one).
    private func withoutDeleting(
        _ comments: [SiteComment], parent: UUID? = nil, keepingPlace: Bool = false, readAt: Int? = nil
    ) -> [SiteComment] {
        var out: [SiteComment] = []
        for (index, comment) in comments.map({ self.withoutRemovedName($0, readAt: readAt) }).enumerated() {
            let deleted = isDeleted(comment.id, readAt: readAt)
            let deleting = !deleted && isDeleting(comment.id) && !isRefused(comment.id, readAt: readAt)
            guard deleting || deleted else {
                out.append(comment)
                continue
            }
            let keepsPlace = parent == nil && (keepingPlace || comment.replyCount > 0)
            if deleting, deletingCopies[comment.id] == nil {
                deletingCopies[comment.id] = (comment, parent ?? comment.id, index, keepsPlace, false, readAt ?? readCounter, accountKey)
            }
            guard keepsPlace else { continue }
            var placeholder = comment
            placeholder.state = .deleted
            placeholder.handle = nil
            placeholder.body = ""
            placeholder.isOwn = false
            placeholder.mentions = []
            out.append(placeholder)
        }
        return out
    }

    /// Messages' pending-delete set changed (`MessagesService.commentsDeleting`): hides any
    /// already-loaded row in `ids` so another open sheet on the same thread does not keep showing
    /// a comment deleted elsewhere, keeping its copy for a later refusal (independent round 43,
    /// item 2). Outcomes are never inferred from this set emptying; confirmations and refusals
    /// arrive on their own durable streams (`deleteConfirmed`, `deleteRefused`; Codex round 49,
    /// items 1 and 2). A sheet that did the delete itself has already removed or marked the row,
    /// so its own state is untouched.
    public func deletingChanged(_ ids: Set<UUID>) {
        guard !isClosed else { return }
        for id in ids {
            refusedAt[id] = nil
            guard let (thread, reply) = position(of: id) else { continue }
            let stored = reply.map { threads[thread].replies[$0] } ?? threads[thread].root
            guard stored.state != .deleted, !stored.isPending else { continue }
            let root = threads[thread].id
            let keepsPlace = reply == nil && (stored.replyCount > 0 || !threads[thread].replies.isEmpty)
            let startedAt = readCounter
            if deletingCopies[id] == nil {
                let copy = withoutRemovedName(stored, readAt: startedAt)
                deletingCopies[id] = (copy, root, reply ?? thread, keepsPlace, true, startedAt, accountKey)
            }
            deletedAt[id] = nil
            refusalsShown.remove(id)
            if keepsPlace {
                withAnimation(SiteCommentsMotion.inPlace) {
                    threads[thread].root.state = .deleted
                    threads[thread].root.handle = nil
                    threads[thread].root.body = ""
                    threads[thread].root.isOwn = false
                    threads[thread].root.mentions = []
                }
            } else {
                withAnimation(SiteCommentsMotion.reflow) { remove(id) }
            }
        }
    }

    /// Messages' Delete was confirmed by the server (`MessagesService.readCommentDeleteConfirmations`):
    /// records a tombstone so earlier in-flight reads never bring the comment back, drops any saved
    /// copy, and removes a still-loaded row (or turns a top-level comment with replies into
    /// "Deleted comment", as Delete does; Codex round 49, item 2).
    public func deleteConfirmed(_ id: UUID) {
        guard !isClosed else { return }
        refusedAt[id] = nil
        deletedAt[id] = readCounter
        deletingCopies[id] = nil
        if deletingTarget == id { deletingTarget = nil }
        refusalsShown.remove(id)
        guard let (thread, reply) = position(of: id) else { return }
        let stored = reply.map { threads[thread].replies[$0] } ?? threads[thread].root
        guard stored.state != .deleted, !stored.isPending else { return }
        let keepsPlace = reply == nil && (stored.replyCount > 0 || !threads[thread].replies.isEmpty)
        if keepsPlace {
            withAnimation(SiteCommentsMotion.inPlace) {
                threads[thread].root.state = .deleted
                threads[thread].root.handle = nil
                threads[thread].root.body = ""
                threads[thread].root.isOwn = false
                threads[thread].root.mentions = []
            }
        } else {
            withAnimation(SiteCommentsMotion.reflow) { remove(id) }
        }
    }

    /// Messages' repeated Delete was refused (`MessagesService.readCommentDeleteRefusals`): always
    /// clears any tombstone and records the refusal so an in-flight read keeps the comment even
    /// before `commentsDeleting` empties (Codex round 49, item 1), then puts back any row this
    /// sheet hid, with "Couldn't delete.". False when this sheet never hid it (every open sheet
    /// hears each refusal; only those that hid the comment act).
    @discardableResult public func deleteRefused(_ id: UUID) -> Bool {
        guard !isClosed else { return false }
        deletedAt[id] = nil
        refusedAt[id] = readCounter
        let isTarget = deletingTarget == id
        if isTarget { deletingTarget = nil }
        if let copy = deletingCopies.removeValue(forKey: id) {
            let isReply = copy.thread != id
            putBack(
                copy.comment, removed: nil, root: copy.thread, at: copy.at, isReply: isReply,
                keptPlace: copy.keptPlace, counted: copy.counted,
                readAt: accountKey == copy.asker ? copy.startedAt : nil
            )
            if isTarget { showsGoneNotice = false }
        } else if isTarget, position(of: id) == nil {
            run { [weak self] in await self?.restoreTarget(id) }
        } else {
            return false
        }
        refusalsShown.insert(id)
        show(toast: String(localized: "Couldn't delete."))
        return true
    }

    /// Whether this sheet holds a pending-delete copy for `id` (Codex round 50, item 4).
    func hasPendingDeleteCopy(for id: UUID) -> Bool { deletingCopies[id] != nil }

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
