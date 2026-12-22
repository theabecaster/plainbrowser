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
    /// The first page only: the server takes site claims.
    public var hasSiteTools = false
    /// The first page only (site claims): the site's owner can hide comments here, and how many
    /// they hid.
    public var isClaimed = false
    public var hiddenCount = 0
    /// The hidden list only: the hidden replies under a comment that is not hidden itself.
    public var hiddenReplies: [UUID: [SiteComment]] = [:]

    public var hasMore: Bool { next != nil }
    /// Every comment the page holds.
    var allComments: [SiteComment] { comments + hiddenReplies.values.joined() }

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

    // Site claims (docs/research/site-claim-design.md). Defaults below for a client without them.

    /// A page of what the site's owner hid: the hidden comments, and the comments whose replies
    /// are hidden with those replies in `hiddenReplies`.
    func hidden(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage
    /// Hide or Pin, or its undoing, by the site's owner; answers how many comments are hidden now.
    func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment: UUID) async throws(SiteCommentsActionError) -> Int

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
    public func hidden(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        SiteCommentsPage(comments: [])
    }

    public func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment: UUID) async throws(SiteCommentsActionError) -> Int {
        throw .server
    }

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

/// What the site's owner hid, on screen over the thread: the same sheet over another read.
struct SiteCommentsHiddenList: Identifiable {
    let id = UUID()
    let model: SiteCommentsModel
}

/// The claim screen over the thread, and whether the account managed the site when it opened.
struct SiteClaimSheet: Identifiable {
    let id = UUID()
    let model: SiteClaimModel
    let managed: Bool
}

/// The hidden list's client: its pages are the hidden comments, and every action on one is the
/// thread's own.
nonisolated struct HiddenSiteComments: SiteCommentsClient {
    let base: any SiteCommentsClient
    /// The thread's own state, which the hidden list's answer leaves out.
    let isReadOnly: Bool
    let mentionsOn: Bool
    let acts: SiteOwnerActs

    func makeID() -> UUID { base.makeID() }
    func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        // A comment hidden a moment ago is in the list only once the server has it.
        if cursor == nil { await acts.settled() }
        var page = try await base.hidden(host: host, cursor: cursor)
        (page.isReadOnly, page.mentionsOn) = (isReadOnly, mentionsOn)
        return page
    }
    func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
        try await base.replies(to: parent, host: host, cursor: cursor)
    }
    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
        try await base.one(comment, host: host)
    }
    func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await base.post(comment, host: host, parent: parent, replyTo: replyTo)
    }
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await base.post(comment, host: host, parent: parent, replyTo: replyTo, mentioning: mentioning)
    }
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, as account: String?
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        try await base.post(comment, host: host, parent: parent, replyTo: replyTo, mentioning: mentioning, as: account)
    }
    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) {
        try await base.setLiked(liked, comment: comment)
    }
    func delete(_ comment: UUID) async throws(SiteCommentsActionError) { try await base.delete(comment) }
    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {
        try await base.report(comment, category: category, note: note)
    }
    func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) { try await base.removeMyName(from: comment) }
    func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError) {
        try await base.removeMyName(from: comment, as: account)
    }
    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome {
        await base.deleteWithinWindow(comment, host: host, tappedAt: tappedAt)
    }
    func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date, as account: String?) async -> SiteCommentDeleteOutcome {
        await base.deleteWithinWindow(comment, host: host, tappedAt: tappedAt, as: account)
    }
    func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment: UUID) async throws(SiteCommentsActionError) -> Int {
        try await base.setOwnerAct(act, on, comment: comment)
    }
}

/// The owner's acts on one site's comments, in the order they were tapped: the thread and its
/// hidden list share them, so the last tap is the server's last word too.
@MainActor final class SiteOwnerActs {
    fileprivate var last: Task<Void, Never>?
    func settled() async { await last?.value }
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
    /// The hidden list: the root is not hidden, and its replies here are the hidden ones alone.
    public var onlyHidden = false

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
    /// This Is My Site: the claim screen, once signed in.
    case claim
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
    /// True when the current phase replaced another shown state (rather than arriving from the
    /// initial loading state), so the view delays insertion only when another state is leaving.
    private(set) var replacesPreviousState = false
    /// The thread is still loading after `FixedChoices.commentsLoadingDelay`.
    public private(set) var showsSpinner = false
    public private(set) var threads: [SiteCommentThread] = []
    /// More top-level comments exist than are loaded: the next page loads as the last one shows.
    public private(set) var hasMore = false
    /// The last next page failed (review §4: it failed silently): the list's foot says so, with
    /// Try Again.
    public private(set) var moreFailed = false
    /// What the foot of an empty list shows while the thread has pages left (bug audit W10: the
    /// first pages held only blocked authors, and the next one failed or the automatic run of
    /// empty pages ended; "No comments yet" with nothing to tap hid the rest of the thread).
    public enum EmptyFoot: Equatable { case loading, failed, more }
    public var emptyFoot: EmptyFoot? {
        // The hidden list's last row was put back: it closes once the server agrees.
        if scope == .hidden, phase == .thread, threads.isEmpty, ownerActs > 0 { return .loading }
        guard phase == .thread, threads.isEmpty, hasMore else { return nil }
        if moreFailed { return .failed }
        return isLoadingMore ? .loading : .more
    }
    public private(set) var isReadOnly = false
    /// Which comments this list holds: the thread, or what the site's owner hid from it.
    public enum Scope: Sendable { case thread, hidden }
    public let scope: Scope
    /// The site's owner can hide comments here, and how many they hid (site claims).
    public private(set) var isClaimed = false
    /// The server takes site claims: without its word nothing here offers one.
    private var hasSiteTools = false
    public private(set) var hiddenCount = 0
    /// The hidden comments, on screen over the thread.
    var hiddenList: SiteCommentsHiddenList?
    /// The claim screen, on screen over the thread.
    var claimSheet: SiteClaimSheet?
    /// A change to the whole thread is on its way: its controls wait.
    private(set) var isChangingMode = false
    /// It did not go through: "Couldn't change that." with OK.
    var modeFailed = false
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
    /// Captures the originating window's side-pane ticket synchronously at the tap before a person
    /// card awaits `service.add` / `freshCheck` (B3).
    @ObservationIgnored public var prepareMessageFriend: (() -> (@MainActor (String) -> Void))?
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

    /// This account's site claims; nil: the sheet offers none (no Messages).
    @ObservationIgnored public var claims: SiteClaims?
    /// The hidden list: the owner's act there, with how many comments are hidden now (nil: it
    /// failed, or something else changed). The thread under it follows.
    @ObservationIgnored var onHiddenChanged: ((Int?) -> Void)?
    /// The hidden list closed before an act of its own failed: the thread says so.
    @ObservationIgnored private var onLateFailure: ((String) -> Void)?
    /// Hides and pins still on their way. While there are any, no read is applied.
    private var ownerActs = 0
    @ObservationIgnored private var actsQueue = SiteOwnerActs()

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
    /// Sub-threads with a page of replies on its way: one request per thread at a time.
    @ObservationIgnored private var loadingReplies: Set<UUID> = []
    /// Observed: the empty list's foot (`emptyFoot`) shows the page on its way.
    private var isLoadingMore = false
    /// One request per comment at a time (value is a tap queued while in flight), and the last
    /// state the server confirmed (for rollback).
    @ObservationIgnored private var likesInFlight: [UUID: Bool?] = [:]
    @ObservationIgnored private var confirmedLikes: [UUID: (isLiked: Bool, count: Int)] = [:]
    /// The post that failed: Try Again with the same words sends the same id (the retry key), so
    /// a post whose answer was lost is never stored twice.
    @ObservationIgnored private var failedPost: (id: UUID, text: String, thread: UUID?, replyTo: String?, mentions: [CommentMentionOut])?
    /// Own posts (pending or confirmed in this sheet) kept locally until a window read contains
    /// them or shows their parent gone (Codex round 55, items 1–3).
    @ObservationIgnored private var ownPosts: [UUID: SiteCommentsWindow.OwnPost] = [:]
    @ObservationIgnored private var nextOwnPostOrder = 0
    @ObservationIgnored private var snapshotParentIDs: Set<UUID> = []
    /// The post on its way: its words (each name as `@handle`) go back to the draft if the sheet
    /// closes before the answer.
    @ObservationIgnored private var pendingText: String?
    /// Whose words the draft is: another account signing in clears it. The shell keeps it with
    /// the draft when the sheet closes.
    @ObservationIgnored public private(set) var draftOwner: SiteCommentDraftOwner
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
    /// The comment a card opened at that Messages was still deleting: a refusal reports it once.
    @ObservationIgnored private var deletingTarget: UUID?
    /// The first wait before a failed window re-read retries (`FixedChoices.commentRestoreRetryFirst`;
    /// shorter in tests).
    @ObservationIgnored var restoreRetry = FixedChoices.commentRestoreRetryFirst
    /// Waits for a retry backoff step; tests inject a gate to observe backoff without fixed sleeps.
    @ObservationIgnored var sleepForRetry: @Sendable (Duration) async -> Void = { duration in
        _ = try? await Task.sleep(for: duration)
    }
    /// Bumped when a window re-read replaces the sheet's rows so the view anchors its scroll
    /// position on the first visible row (window re-read, lead decision).
    public private(set) var windowVersion = 0
    /// Thread IDs immediately before the last window replacement so the view can check whether
    /// rows above the leading visible thread changed without scanning or allocating while scrolling.
    @ObservationIgnored private(set) var previousWindowThreadIDs: [UUID] = []
    /// Completed window re-reads applied to the sheet, for tests to synchronize without sleeps.
    @ObservationIgnored private(set) var windowReadsForTesting = 0
    /// Single generation counter: newest load or window re-read wins (window re-read, lead decision).
    @ObservationIgnored private var windowGeneration = 0
    /// Events during a running window re-read mark it dirty so one more read runs when it ends
    /// (window re-read, lead decision).
    @ObservationIgnored private var windowDirty = false
    @ObservationIgnored private var windowTask: Task<Void, Never>?
    @ObservationIgnored private var windowSleep: Task<Void, Never>?
    @ObservationIgnored private var highlightTask: Task<Void, Never>?
    @ObservationIgnored private var didStartLoad = false
    /// Loaded top-level page count and per-thread loaded reply page counts for window re-reads.
    @ObservationIgnored private(set) var loadedTopPages = 0
    @ObservationIgnored private var loadedReplyPages: [UUID: Int] = [:]
    /// Navigation target from `openAt` or `startAt`, kept while the sheet may re-read it.
    @ObservationIgnored private var cardTarget: SiteCommentsWindow.CardTarget?
    @ObservationIgnored private var cardPin = SiteCommentsWindow.CardPin()
    @ObservationIgnored private var didMarkCardTarget = false
    /// Friends last seen blocked in `mentionFriends()` (nil until the first `friendsChanged()`),
    /// so direct `friendsChanged()` calls detect friend block/unblock transitions.
    @ObservationIgnored private var knownBlockedFriends: Set<String>?
    /// Comments hidden locally while a Delete is pending in this sheet or in Messages.
    @ObservationIgnored private var hiddenDeletes: Set<UUID> = []
    /// Comments whose Delete outcome already landed while `isDeleting` has not yet cleared.
    @ObservationIgnored private var settledDeletes: Set<UUID> = []
    /// Active local `delete(_:)` attempts, keyed by comment id to a per-attempt token: cleared
    /// when a confirmation or refusal arrives so a late `.pending` answer never re-hides the row.
    @ObservationIgnored private var activeDeletes: [UUID: UUID] = [:]
    /// Refusals already handled via `deleteWithinWindow`'s direct `.notDeleted` answer so the
    /// duplicate `commentDeleteRefused` event does not repeat the toast.
    @ObservationIgnored private var handledDeleteRefusals: Set<UUID> = []

    /// - Parameters:
    ///   - openAt: the comment a Messages card named; the sheet opens at it.
    ///   - startAt: the comment a link was opened from; the thread comes back at it.
    ///   - draft: this host's draft, kept in memory while the app runs.
    ///   - draftOwner: whose words `draft` is; nil: the account's own.
    public init(
        host: String, account: SiteCommentsAccount, client: any SiteCommentsClient, openAt: UUID? = nil, startAt: UUID? = nil,
        draft: String = "", draftOwner: SiteCommentDraftOwner? = nil, tintHold: Duration = FixedChoices.commentSharedTintHold,
        scope: Scope = .thread, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.host = host
        self.scope = scope
        self.account = account
        self.draftOwner = draftOwner ?? SiteCommentDraftOwner(account)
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
        (ownPosts, snapshotParentIDs, cardPin) = ([:], [], .init())
        spinner?.cancel()
        toastTask?.cancel()
        highlightTask?.cancel()
        windowDirty = false
        windowSleep?.cancel()
        windowSleep = nil
        windowTask?.cancel()
        windowTask = nil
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

    /// True when no client work or window re-read is in flight, for tests to wait without sleeps.
    var isIdleForTesting: Bool { work.isEmpty && windowTask == nil && !windowDirty && ownerActs == 0 }
    /// The top-level cursor currently loaded, for tests to compare against a window read of truth.
    var loadedTopCursorForTesting: String? { nextCursor }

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
    /// composer's place holds follows it, and an identity change invalidates and re-reads the
    /// window so a held read from the old account never lands (Codex round 53, item 1).
    public func accountChanged(_ account: SiteCommentsAccount) {
        guard account != self.account else { return }
        let identityChanged = !SiteCommentsWindow.sameAccountIdentity(self.account, account)
        // The draft was the previous account's: the next one never sees its words.
        let draftGoes = draftOwner.follow(account)
        var droppedOwnIDs: Set<UUID> = []
        var droppedSnapshotIDs: Set<UUID> = []
        // Clear in-flight like state only on an identity change, not for `hasConversations` (Codex round 54, item 2).
        if identityChanged {
            droppedOwnIDs = Set(ownPosts.keys)
            droppedSnapshotIDs = snapshotParentIDs
            (likesInFlight, confirmedLikes, snapshotParentIDs) = ([:], [:], [])
            // Drop the previous account's kept posts and parent snapshots so the new account's
            // window read is the truth (Codex round 56, item 2).
            (ownPosts, failedPost, mentionCountsRead) = ([:], nil, [:])
            (hiddenDeletes, settledDeletes, activeDeletes, handledDeleteRefusals, deletingTarget) = ([], [], [:], [], nil)
        }
        withAnimation(SiteCommentsMotion.quick) {
            self.account = account
            if !isSignedIn { replyTarget = nil }
            if draftGoes {
                setDraft("")
                pendingText = nil
                pageRemoved = false
                replyTarget = nil
            }
            if identityChanged {
                (postFailure, limitEnds) = (nil, nil)
                // Remove account-local rows synchronously so the next account never sees the
                // previous account's unconfirmed text or parent snapshots while the read is held
                // or failing (Codex round 57, item 1).
                removeLocalAccountRows(ownIDs: droppedOwnIDs, snapshotParentIDs: droppedSnapshotIDs)
            }
            markOwn(clearLikes: identityChanged)
        }
        friendsChanged()
        if identityChanged { windowGeneration += 1; refreshWindow() }
        hiddenList?.model.accountChanged(account)
    }

    /// Removes rows that belong only to the previous account's local state (its pending or kept
    /// own posts and parent snapshots not supplied by the window read) before the replacement read
    /// answers (Codex round 57, item 1).
    private func removeLocalAccountRows(ownIDs: Set<UUID>, snapshotParentIDs: Set<UUID>) {
        threads.removeAll { thread in
            snapshotParentIDs.contains(thread.id) || ownIDs.contains(thread.id) || thread.root.isPending
        }
        for index in threads.indices {
            let posted = threads[index].posted
            let removedPending = threads[index].replies.filter(\.isPending).count
            threads[index].replies.removeAll { reply in
                ownIDs.contains(reply.id) || reply.isPending || posted.contains(reply.id)
            }
            threads[index].posted = []
            if removedPending > 0 {
                threads[index].root.replyCount = max(threads[index].replies.count, threads[index].root.replyCount - removedPending)
            }
            if threads[index].earlierReplies > 0 {
                threads[index].earlierReplies = threads[index].replies.isEmpty
                    ? 0
                    : max(0, threads[index].root.replyCount - threads[index].replies.count)
            }
            if threads[index].root.replyCount == 0 || (!threads[index].didLoadReplies && threads[index].replies.isEmpty) {
                threads[index].isExpanded = false
            }
        }
        loadedReplyPages = loadedReplyPages.filter { id, _ in threads.contains { $0.id == id } }
        if let target = replyTarget, !threads.contains(where: { $0.id == target.thread }) { replyTarget = nil }
    }

    /// Whose comments are one's own follows the account: after a sign-in in the open sheet, the
    /// rows read earlier get Delete and lose Report; after a sign-out, the reverse. Handles are
    /// unique. Hearts are not known for rows read signed out: a tap answers with the truth.
    private func markOwn(clearLikes: Bool = false) {
        for index in threads.indices {
            if clearLikes { threads[index].posted = [] }
            threads[index].root = ownComment(threads[index].root, clearLikes: clearLikes)
            for reply in threads[index].replies.indices {
                threads[index].replies[reply] = ownComment(threads[index].replies[reply], clearLikes: clearLikes)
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
            // The thread's own state wins over everything else in the sheet; re-read through the
            // window loop so a definitive top-level off answer settles and transient or
            // contradictory answers follow retry backoff (Codex round 56, item 1; Codex round 57, item 3).
            refreshWindow()
        case .signedOut: accountChanged(.signedOut)
        case .banned:
            if case .banned = account { return }
            accountChanged(.banned(rule: nil))
        case .gone:
            if let comment {
                ownPosts = ownPosts.filter { $0.key != comment && $0.value.parentID != comment }
                withAnimation(SiteCommentsMotion.reflow) { remove(comment) }
            }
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
        // The tap was in the hidden list over the thread: it goes on there.
        if let hiddenList {
            accountChanged(account)
            return hiddenList.model.signedIn(as: account, resuming: intent)
        }
        accountChanged(account)
        guard isSignedIn, let intent else { return }
        switch intent {
        case .comment: focusField()
        case .claim: openClaim()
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

    /// Starts the initial load once for the sheet's view task without resetting an already-loaded
    /// thread to `.loading` if SwiftUI re-runs the task.
    public func loadIfNeeded() async {
        guard !didStartLoad else { return }
        await load()
    }

    public func load() async {
        guard !isClosed else { return }
        didStartLoad = true
        windowGeneration += 1
        let gen = windowGeneration
        windowDirty = false
        windowSleep?.cancel()
        (phase, moreFailed, showsSpinner, isLoadingMore) = (.loading, false, false, false)
        (loadingReplies, loadedTopPages, nextCursor, hasMore, loadedReplyPages) = ([], 0, nil, false, [:])
        cardTarget = openAt.map { .init(id: $0, marks: true) } ?? startAt.map { .init(id: $0, marks: false) }
        (openAt, startAt, cardPin, didMarkCardTarget, snapshotParentIDs) = (nil, nil, .init(), false, [])
        ownPosts = ownPosts.filter { $0.value.comment.isPending }
        spinner?.cancel()
        spinner = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.commentsLoadingDelay)
            guard let self, !Task.isCancelled, self.phase == .loading else { return }
            withAnimation(SiteCommentsMotion.arrive) { self.showsSpinner = true }
        }
        let result: Result<SiteCommentsPage, SiteCommentsReadError>
        do { result = .success(try await client.read(host: host, cursor: nil)) } catch { result = .failure(error) }
        spinner?.cancel()
        guard !isClosed, !Task.isCancelled, gen == windowGeneration else { return }
        applyFirstPage(result)
        if case .success(let page) = result {
            if let target = cardTarget {
                await openCardTarget(target, in: page, generation: gen)
                guard !isClosed, !Task.isCancelled, gen == windowGeneration else { return }
            }
            // A first page of which nothing shows here still has the rest of the thread behind it.
            if threads.isEmpty, hasMore { loadMore() }
        }
        onFirstShown?()
        onFirstShown = nil
    }

    /// The thread's own state: a later read can turn an open thread off (it wins over the list).
    public func show(_ result: Result<SiteCommentsPage, SiteCommentsReadError>) {
        windowGeneration += 1
        windowDirty = false
        windowSleep?.cancel()
        applyFirstPage(result)
    }

    private var blockedFriendIDs: Set<String> { Set(mentionFriends().filter(\.isBlocked).map { $0.id.lowercased() }) }

    private var orderedOwnPosts: [SiteCommentsWindow.OwnPost] { ownPosts.values.sorted { $0.order < $1.order } }

    private func pageContext(
        for comments: [SiteComment] = [], authors: Set<String> = [], ids: Set<UUID> = [], blockedFriends: Set<String>? = nil
    ) -> SiteCommentsWindow.PageContext {
        var (allAuthors, allIDs) = (authors, ids)
        for comment in comments + ownPosts.values.compactMap(\.parent) {
            if comment.state != .deleted, let author = comment.authorID?.lowercased() { allAuthors.insert(author) }
            allIDs.insert(comment.id)
        }
        allIDs.formUnion(ownPosts.keys)
        let blocked = Set(allAuthors.filter { isBlocked($0) }).union(blockedFriends ?? blockedFriendIDs)
        let deleting = Set(allIDs.filter { isPendingDelete($0) })
        return .init(blocked: blocked, deleting: deleting, ownPosts: orderedOwnPosts, account: account, ownID: ownAccountID()?.lowercased())
    }

    private func finishPage(_ applied: SiteCommentsWindow.PageResult) {
        if applied.pinnedResolved { cardPin.replyID = nil }
        if let rootID = cardPin.rootID, applied.resolvedRoots.contains(rootID) { cardPin.rootID = nil }
        snapshotParentIDs.subtract(applied.resolvedRoots)
        snapshotParentIDs.formUnion(applied.snapshotParents)
        for id in applied.serverIDs where ownPosts[id]?.parentID.map({ !snapshotParentIDs.contains($0) }) ?? true {
            ownPosts[id] = nil
        }
        hiddenDeletes.formUnion(applied.hiddenByDelete)
        if let failed = failedPost, applied.presentIDs.contains(failed.id), comment(failed.id)?.isPending == false { reconcileFailedPost(failed.id) }
    }

    private func applyFirstPage(_ result: Result<SiteCommentsPage, SiteCommentsReadError>) {
        didStartLoad = true
        let wasLoading = phase == .loading
        let next: SiteCommentsPhase = switch result {
        case .success: .thread
        case .failure(.failed(let failure)): .failed(failure)
        case .failure(.off(let off)): .off(off)
        }
        (loadingReplies, isLoadingMore, loadedReplyPages, snapshotParentIDs) = ([], false, [:], [])
        if next != .thread {
            (likesInFlight, confirmedLikes, loadedTopPages, nextCursor, hasMore) = ([:], [:], 0, nil, false)
            (showsGoneNotice, cardTarget, cardPin, deletingTarget, ownPosts) = (false, nil, .init(), nil, [:])
        }
        // From nothing the state fades in; from another state, the old one leaves first.
        let applied: SiteCommentsWindow.PageResult? = withAnimation(wasLoading ? SiteCommentsMotion.arrive : SiteCommentsMotion.stateLeave) {
            replacesPreviousState = !wasLoading
            (showsSpinner, phase) = (false, next)
            guard case .success(let page) = result else {
                (threads, replyTarget, postFailure) = ([], nil, nil)
                return nil
            }
            loadedTopPages = 1
            var built: [SiteCommentThread] = []
            let res = SiteCommentsWindow.applyTopPage(page, to: &built, replacing: true, pinnedRootID: nil, context: pageContext(for: page.allComments))
            (threads, hasMore, nextCursor, isReadOnly, mentionsOn) = (built, page.hasMore, page.next, page.isReadOnly, page.mentionsOn)
            (isClaimed, hiddenCount) = (page.isClaimed, page.hiddenCount)
            if page.hasSiteTools { hasSiteTools = true }
            return res
        }
        if let applied { finishPage(applied) }
        friendsChanged()
    }

    /// The last loaded comment is on screen: the next page, ranked within itself and applied
    /// through the window builder. A page of which nothing shows here (every comment by a
    /// blocked account) is followed by the next, a few times at most.
    public func loadMore() { loadMore(emptyPagesLeft: 5) }

    private func loadMore(emptyPagesLeft: Int) {
        guard hasMore, !isLoadingMore, phase == .thread, let cursor = nextCursor else { return }
        isLoadingMore = true
        if moreFailed { withAnimation(SiteCommentsMotion.quick) { moreFailed = false } }
        let (startGen, startTopPages, startAccount) = (windowGeneration, max(1, loadedTopPages), account)
        run { [weak self] in
            guard let self else { return }
            let interval = Signposts.signposter.beginInterval(Signposts.commentsPage, id: Signposts.signposter.makeSignpostID())
            let result = await SiteCommentsWindow.fetchTopPage(host: self.host, cursor: cursor, client: self.client)
            Signposts.signposter.endInterval(Signposts.commentsPage, interval)
            guard !self.isClosed, self.phase == .thread else { return }
            self.isLoadingMore = false
            guard SiteCommentsWindow.sameAccountIdentity(startAccount, self.account) else { return } // (Codex round 53, item 1)
            switch result {
            case .failure(let error):
                guard startGen == self.windowGeneration, self.windowTask == nil else { return } // (Codex round 53, item 4)
                if case .off = error { return self.show(result) }
                withAnimation(SiteCommentsMotion.quick) { self.moreFailed = true }
                UIAccessibility.post(notification: .announcement, argument: SiteCommentsWording.moreFailed)
            case .success(let page):
                guard startGen == self.windowGeneration, self.windowTask == nil, self.ownerActs == 0 else {
                    // Extend the window and re-read from the start so filtered pages converge (window re-read, lead decision).
                    self.loadedTopPages = max(self.loadedTopPages, startTopPages + 1)
                    return self.refreshWindow()
                }
                let (mentionsChanged, readOnlyChanged) = (page.mentionsOn != self.mentionsOn, page.isReadOnly != self.isReadOnly)
                if mentionsChanged { self.mentionsOn = page.mentionsOn }
                let applied = withAnimation(SiteCommentsMotion.arrive) {
                    let res = SiteCommentsWindow.applyTopPage(
                        page, to: &self.threads, replacing: false,
                        pinnedRootID: self.cardPin.rootID, snapshotParentIDs: self.snapshotParentIDs,
                        context: self.pageContext(for: page.allComments)
                    )
                    (self.hasMore, self.nextCursor, self.loadedTopPages) = (page.hasMore, page.next, startTopPages + 1)
                    if readOnlyChanged { self.isReadOnly = page.isReadOnly; if page.isReadOnly { self.replyTarget = nil } }
                    return res
                }
                self.finishPage(applied)
                // Strip eligibility depends on both `mentionsOn` and `isReadOnly` (Codex round 45, item 5).
                if mentionsChanged || readOnlyChanged { self.friendsChanged() }
                if !applied.addedVisible, page.hasMore, emptyPagesLeft > 0 { self.loadMore(emptyPagesLeft: emptyPagesLeft - 1) }
            }
        }
    }

    /// Opens the thread at a shared comment using `/one` for navigation only when absent from page 1.
    private func openCardTarget(_ target: SiteCommentsWindow.CardTarget, in firstPage: SiteCommentsPage, generation gen: Int) async {
        // The hidden list opens at the comment when its first page has it, else at its top.
        if scope == .hidden {
            if comment(target.id) != nil { applyCardOutcome(.found(target.id)) }
            return cardTarget = nil
        }
        if let raw = firstPage.comments.first(where: { $0.id == target.id }) {
            if raw.state == .deleted || isAuthorHidden(raw) { return applyCardOutcome(.gone) }
            if isPendingDelete(raw.id) { hiddenDeletes.insert(raw.id); return applyCardOutcome(.pendingDelete(raw.id)) }
            return applyCardOutcome(.found(raw.id))
        }
        let found: (comment: SiteComment, parent: SiteComment?)?
        do throws(SiteCommentsReadError) { found = try await client.one(target.id, host: host) } catch {
            guard !isClosed, gen == windowGeneration else { return }
            if case .off = error { show(.failure(error)) }
            return
        }
        guard !isClosed, !Task.isCancelled, gen == windowGeneration else { return }
        guard let found, found.comment.state != .deleted, !isAuthorHidden(found.comment), found.parent.map({ !isAuthorHidden($0) }) ?? true else {
            return applyCardOutcome(.gone)
        }
        guard !isPendingDelete(found.comment.id) else {
            hiddenDeletes.insert(found.comment.id)
            return applyCardOutcome(.pendingDelete(found.comment.id))
        }
        if found.comment.isHidden || found.parent?.isHidden == true { return applyCardOutcome(.hidden(found.comment.id)) }
        let placed = SiteCommentsWindow.placeCard(
            .init(comment: found.comment, parent: found.parent), into: &threads,
            context: pageContext(for: found.parent.map { [$0] } ?? [])
        )
        cardPin = placed.pin
        hiddenDeletes.formUnion(placed.hiddenByDelete)
        applyCardOutcome(.found(found.comment.id))
    }

    private func applyCardOutcome(_ outcome: SiteCommentsWindow.CardOutcome) {
        switch outcome {
        case .none: break
        case .found(let id):
            showsGoneNotice = false
            let wasDeleting = deletingTarget == id
            if wasDeleting { deletingTarget = nil }
            if !didMarkCardTarget {
                didMarkCardTarget = true
                if !wasDeleting, let target = cardTarget { markOpened(id: id, marks: target.marks) }
            }
        case .pendingDelete(let id):
            deletingTarget = id
            if !didMarkCardTarget, let target = cardTarget { showsGoneNotice = target.marks }
        case .hidden(let id):
            // The site's owner hid it: a link to it opens the list it is in. One hidden while the
            // thread is open leaves it.
            let opens = !didMarkCardTarget && cardTarget?.marks == true
            (cardTarget, cardPin, didMarkCardTarget) = (nil, .init(), true)
            if opens { openHidden(at: id) }
        case .gone:
            if !didMarkCardTarget, let target = cardTarget { showsGoneNotice = target.marks }
            (cardTarget, cardPin) = (nil, .init())
        }
    }

    private func markOpened(id: UUID, marks: Bool) {
        if let (thread, reply) = position(of: id) { scroll(to: reply == nil ? id : threads[thread].id, atTop: true, reply: reply == nil ? nil : id) }
        guard marks else { return }
        (openedAt, highlighted) = (id, id)
        highlightTask?.cancel()
        highlightTask = Task { [weak self, tintHold] in
            try? await Task.sleep(for: tintHold)
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            self.highlighted = nil
        }
    }

    /// Opens or closes a sub-thread in place. The button answers at once; the first opening
    /// loads the first replies, which arrive under it.
    public func toggleReplies(of id: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        let opens = !threads[index].isExpanded
        withAnimation(SiteCommentsMotion.reflow) {
            threads[index].isExpanded = opens
            // Re-attach kept own replies when re-expanding an already-loaded sub-thread (tier 1, ea8127d8d).
            if opens, threads[index].didLoadReplies {
                let ctx = pageContext(for: threads[index].replies)
                var seen = Set(threads[index].replies.map(\.id))
                for post in ctx.ownPosts where post.parentID == id && !ctx.deleting.contains(post.comment.id)
                    && !SiteCommentsWindow.isHidden(post.comment, ctx.blocked) && seen.insert(post.comment.id).inserted
                {
                    let row = ownComment(post.comment)
                    threads[index].replies.append(row)
                    threads[index].posted.insert(row.id)
                    // Pending replies are absent from the server count, so add them back before a
                    // refusal can subtract from it; confirmed ones only ensure the count covers
                    // shown rows, matching `insertOwnPosts` (Codex round 58, item 1).
                    if row.isPending {
                        threads[index].root.replyCount += 1
                    } else {
                        if snapshotParentIDs.contains(id), let parent = post.parent {
                            threads[index].root.replyCount = max(threads[index].root.replyCount, parent.replyCount)
                        }
                        threads[index].root.replyCount = max(threads[index].root.replyCount, threads[index].replies.count)
                    }
                }
            }
        }
        if opens, !threads[index].didLoadReplies, threads[index].earlierReplies == 0 { loadReplies(of: id) }
    }

    public func moreReplies(of id: UUID) { loadReplies(of: id) }

    /// Loads a sub-thread's next reply page through `SiteCommentsWindow` in server order, merging
    /// any card-pinned reply into its server position instead of appending blindly (Codex round 54, item 3).
    private func loadReplies(of id: UUID, emptyPagesLeft: Int = 5) {
        guard let thread = threads.first(where: { $0.id == id }), !loadingReplies.contains(id) else { return }
        loadingReplies.insert(id)
        let fromStart = thread.earlierReplies > 0 || !thread.didLoadReplies
        let cursor = fromStart ? nil : thread.cursor
        let (startGen, startPages, startAccount, blocked) = (windowGeneration, fromStart ? 0 : max(1, loadedReplyPages[id] ?? 1), account, blockedFriendIDs)
        run { [weak self] in
            guard let self else { return }
            let interval = Signposts.signposter.beginInterval(Signposts.commentsReplies, id: Signposts.signposter.makeSignpostID())
            let result = await SiteCommentsWindow.fetchReplies(
                of: id, host: self.host, from: cursor, plan: .init(pages: 1, exhausted: false), blocked: blocked, client: self.client
            )
            Signposts.signposter.endInterval(Signposts.commentsReplies, interval)
            guard !self.isClosed, self.phase == .thread else { return }
            self.loadingReplies.remove(id)
            guard SiteCommentsWindow.sameAccountIdentity(startAccount, self.account) else { return } // (Codex round 53, item 1)
            guard let index = self.threads.firstIndex(where: { $0.id == id }) else { return }
            switch result {
            case .success(let rawReplies):
                guard startGen == self.windowGeneration, self.windowTask == nil, self.ownerActs == 0 else {
                    // Extend the reply window and re-read from the start (window re-read, lead decision).
                    self.loadedReplyPages[id] = max(self.loadedReplyPages[id] ?? 0, startPages + rawReplies.pages)
                    (self.threads[index].didLoadReplies, self.threads[index].earlierReplies) = (true, 0)
                    return self.refreshWindow()
                }
                let pinned = self.cardPin.replyID.flatMap { replyID in self.threads[index].replies.first { $0.id == replyID } }
                let context = self.pageContext(for: rawReplies.comments + self.threads[index].replies)
                let applied = withAnimation(SiteCommentsMotion.reflow) {
                    SiteCommentsWindow.applyReplies(rawReplies, to: &self.threads[index], replacing: fromStart, pinnedReply: pinned, includeOwnPosts: true, context: context)
                }
                self.loadedReplyPages[id] = startPages + rawReplies.pages
                self.finishPage(applied)
                if !applied.addedVisible, rawReplies.next != nil, emptyPagesLeft > 0 { self.loadReplies(of: id, emptyPagesLeft: emptyPagesLeft - 1) }
            case .failure(let error):
                guard startGen == self.windowGeneration, self.windowTask == nil else { return } // (Codex round 53, item 4)
                if case .changed(let change) = error { return self.apply(change, comment: id) }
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
            // is sent. The field still holds it, its names as the new account's friends allow,
            // unless another account signing in cleared it (`draftOwner`).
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
                to: destination, page: shownPage, retriedID: own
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
        to destination: PostDestination, page shownPage: String?, retriedID: UUID? = nil
    ) {
        // If recovery already confirmed or cleared the tap-captured retry id, do not send again (Codex round 53, item 6).
        if let retriedID, failedPost?.id != retriedID || comment(retriedID)?.isPending == false {
            if failedPost?.id == retriedID { reconcileFailedPost(retriedID) }
            else if !isClosed, !isLimited { withAnimation(SiteCommentsMotion.quick) { postFailure = nil } }
            if !isClosed, comment(retriedID)?.isPending == false { scroll(to: retriedID, atTop: destination.target == nil) }
            return
        }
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
        var parentSnapshot = target.flatMap { t in threads.first { $0.id == t.thread }?.root }
        parentSnapshot?.replyCount += 1
        nextOwnPostOrder += 1
        ownPosts[pending.id] = .init(comment: pending, parent: parentSnapshot, order: nextOwnPostOrder)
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
        if let target, let index = threads.firstIndex(where: { $0.id == target.thread }), !threads[index].didLoadReplies {
            if threads[index].earlierReplies > 0 {
                threads[index].earlierReplies = 0
                loadReplies(of: target.thread)
            } else if threads[index].root.replyCount > threads[index].posted.count {
                loadReplies(of: target.thread)
            }
        }
        scroll(to: pending.id, atTop: target == nil)
        let asker = accountKey
        let writer = draftOwner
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
            let wasPending = self.ownPosts[pending.id]?.comment.isPending == true
            switch result {
            case .success(let stored):
                // Answered in the hidden list: the thread under it reads the reply.
                if self.scope == .hidden { self.lostRows = true }
                if wasPending, let entry = self.ownPosts.removeValue(forKey: pending.id), self.accountKey == asker, !self.hiddenDeletes.contains(pending.id) {
                    self.ownPosts[stored.id] = .init(comment: stored, parent: entry.parent, order: entry.order)
                }
                withAnimation(SiteCommentsMotion.quick) {
                    if (wasPending || self.accountKey != asker), !self.hiddenDeletes.contains(pending.id), self.comment(pending.id)?.isPending == true {
                        self.update(pending.id) { $0 = self.ownComment(stored, clearLikes: self.accountKey != asker) }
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
                self.refreshWindow()
            case .failure where self.accountKey != asker:
                self.ownPosts[pending.id] = nil
                // Another account (or none) since the tap, and the post was refused for it
                // (Messages sends a post only as the account that tapped): the words come back
                // as plain words, with no names of the old account's friends and no line; the
                // sheet already shows the new account.
                if let existing = self.comment(pending.id), !existing.isPending {
                    withAnimation(SiteCommentsMotion.quick) {
                        self.isPosting = false
                        self.pageRemoved = false
                    }
                    self.refreshWindow()
                    return
                }
                withAnimation(SiteCommentsMotion.reflow) {
                    if self.comment(pending.id)?.isPending == true { self.remove(pending.id) }
                    self.isPosting = false
                    // Only while the draft is still the writer's: another account never gets the
                    // old account's words back.
                    if self.draftOwner == writer { self.setDraft(text) }
                }
                self.refreshWindow()
            case .failure(let failure):
                self.ownPosts[pending.id] = nil
                // A concurrent read already confirmed the comment is stored: keep it and do not
                // restore a retry draft (Codex round 51, item 3).
                if let existing = self.comment(pending.id), !existing.isPending {
                    withAnimation(SiteCommentsMotion.quick) {
                        self.isPosting = false
                        self.pageRemoved = false
                    }
                    if failure != .changed(.off) { self.refreshWindow() }
                    return
                }
                self.failedPost = (pending.id, text, target?.thread, replyToAccount, sent.mentions)
                withAnimation(SiteCommentsMotion.reflow) {
                    if self.comment(pending.id)?.isPending == true { self.remove(pending.id) }
                    self.isPosting = false
                    // The draft comes back with its remaining names and over-limit friends as
                    // spaced `@handle` words so an unchanged retry matches `failedPost` (design
                    // §1.6; Codex round 46, item 3).
                    if self.draftOwner == writer {
                        self.setDraft(draft.text, tokens: draft.tokens)
                        self.replyTarget = target
                    }
                    // A changed thread or account is shown in the composer's place, not as a line.
                    if case .changed = failure {} else { self.postFailure = failure }
                }
                Haptic.failed.play()
                if failure != .changed(.off) { self.refreshWindow() }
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
    /// server sees taps in the order they were made; a window read during a like write is truth
    /// (window re-read, lead decision).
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
        if likesInFlight[id] != nil {
            likesInFlight[id] = .some(liked)
            return
        }
        sendLike(liked, comment: id)
    }

    private func sendLike(_ liked: Bool, comment id: UUID) {
        likesInFlight[id] = .some(nil)
        let asker = accountKey
        let startGen = windowGeneration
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
            guard !self.isClosed, self.accountKey == asker else { return }
            if self.phase != .thread {
                self.likesInFlight.removeValue(forKey: id)
                self.confirmedLikes[id] = nil
                if self.phase == .loading {
                    if case .success = result { self.refreshWindow() }
                    else if case .failure(.changed(.gone)) = result { self.refreshWindow() }
                }
                return
            }
            let queued = self.likesInFlight.removeValue(forKey: id) ?? nil
            // The server's answer is the truth (the heart is this phone's memory).
            if case .success(let answer) = result { self.confirmedLikes[id] = answer }
            if case .failure(.changed(.gone)) = result {
                // Definitive disappearance re-reads regardless of rollback state (Codex round 54, item 2).
                self.confirmedLikes[id] = nil
                self.show(toast: SiteCommentsWording.gone)
                self.refreshWindow()
                return
            }
            guard let confirmed = self.confirmedLikes[id] else { return }
            if case .success = result, let queued, queued != confirmed.isLiked {
                return self.sendLike(queued, comment: id)
            }
            self.confirmedLikes[id] = nil
            let shouldApply = if case .success = result { true } else { self.windowGeneration == startGen && self.windowTask == nil }
            if shouldApply {
                withAnimation(SiteCommentsMotion.like) {
                    self.update(id) {
                        guard $0.state == .visible else { return }
                        $0.isLiked = confirmed.isLiked
                        $0.likeCount = confirmed.count
                    }
                }
            }
            switch result {
            case .success:
                // If any read was in flight while this like settled, re-read the window so the
                // older read cannot overwrite the newer like state (window re-read, lead decision).
                if self.windowTask != nil || self.isLoadingMore || !self.loadingReplies.isEmpty {
                    self.refreshWindow()
                }
            case .failure(.changed(let change)): self.apply(change, comment: id)
            case .failure(let error):
                if !shouldApply { self.refreshWindow() }
                self.show(toast: Self.message(error, else: String(localized: "Couldn't like.")))
            }
        }
    }

    private func finishDelete(id: UUID, attempt: UUID, confirmed: Bool) -> Bool {
        guard !isClosed, activeDeletes[id] == attempt else { return false }
        activeDeletes[id] = nil
        hiddenDeletes.remove(id)
        if isDeleting(id) { settledDeletes.insert(id) }
        if confirmed {
            if cardTarget?.id == id { (cardTarget, cardPin) = (nil, .init()) }
            ownPosts[id] = nil
            refreshWindow()
        }
        return true
    }

    /// Deletes one's own comment, with no confirmation (it affects one item). A reply, or a
    /// comment without replies, goes; a comment with replies stays as "Deleted comment". Every
    /// definite outcome re-reads the loaded window (window re-read, lead decision).
    public func delete(_ comment: SiteComment) {
        guard let place = position(of: comment.id) else { return }
        let id = comment.id
        Haptic.close.play()
        hideForDelete(id, at: place)
        settledDeletes.remove(id)
        hiddenDeletes.insert(id)
        handledDeleteRefusals.remove(id)
        let attempt = UUID()
        activeDeletes[id] = attempt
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
                if !self.finishDelete(id: id, attempt: attempt, confirmed: true), !self.isClosed, self.activeDeletes[id] == nil { self.refreshWindow() }
                return
            case .pending:
                return
            case .notDeleted(let error):
                // Messages tells every open sheet of a refusal, this one too: whichever comes
                // first puts the comment back, once, with one line.
                guard self.finishDelete(id: id, attempt: attempt, confirmed: false) else { return }
                if error != .changed(.gone) { self.handledDeleteRefusals.insert(id) }
                failure = error
            case .outsideWindow:
                do throws(SiteCommentsActionError) {
                    try await self.client.delete(id)
                    _ = self.finishDelete(id: id, attempt: attempt, confirmed: true)
                    return
                } catch {
                    guard self.finishDelete(id: id, attempt: attempt, confirmed: false) else { return }
                    failure = error
                }
            }
            guard !self.isClosed, let failure else { return }
            if failure != .changed(.off) { self.refreshWindow() }
            if failure == .changed(.gone) { return }
            // Another account (or none) since the tap: the comment is still there, the sheet
            // already shows the new account, and the old one's answer changes nothing else.
            if self.accountKey != asker || self.phase != .thread { return }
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
        hideAuthor(of: comment)
        refreshWindow()
    }

    private func hideAuthor(of comment: SiteComment) {
        guard let handle = comment.handle else { return }
        lostRows = true
        withAnimation(SiteCommentsMotion.reflow) {
            threads.removeAll { $0.root.handle == handle }
            for index in threads.indices {
                let before = threads[index].replies.count
                threads[index].replies.removeAll { $0.handle == handle }
                threads[index].root.replyCount = max(0, threads[index].root.replyCount - (before - threads[index].replies.count))
            }
            dropEmptyGroups()
            if let target = replyTarget, target.handle == handle || !threads.contains(where: { $0.id == target.thread }) {
                replyTarget = nil
            }
        }
    }

    public func copy(_ comment: SiteComment) {
        UIPasteboard.plain.string = comment.body
        Haptic.success.play()
    }

    // MARK: The site's owner (docs/research/site-claim-design.md §4.5)

    /// This account's claim on the site, if it has one.
    var ownClaim: SiteClaim? { isSignedIn ? claims?.claim(for: host) : nil }
    /// The account manages this site now: Hide, Pin and the thread's own switches.
    public var canManage: Bool { ownClaim?.canManage == true }

    /// The thread is off by this account's own doing, and it can turn it on again.
    var canTurnOn: Bool { ownClaim?.canTurnOn == true }

    /// What the header's menu holds (`docs/state-rules.md`).
    enum SiteMenu: Equatable {
        case none
        /// This Is My Site, for anyone who has no claim here, on a server that takes claims.
        case claim
        /// Your Site, and the thread's switches while the account manages it.
        case own(manages: Bool)
    }

    var siteMenu: SiteMenu {
        guard scope == .thread, let claims, phase != .off(.everywhere) else { return .none }
        // The thread's answer says it; a thread that is off brings none, and there the server's
        // own list of this account's claims does.
        let offered: SiteMenu = hasSiteTools || (isSignedIn && claims.hasAnswer) ? .claim : .none
        switch account {
        case .banned, .settingUp: return .none
        case .signedOut: return offered
        case .signedIn:
            guard let ownClaim, ownClaim.state != .ended else { return offered }
            return .own(manages: ownClaim.canManage)
        }
    }

    /// Hide: a comment that can be read and is not hidden yet.
    public func canHide(_ comment: SiteComment) -> Bool {
        canManage && comment.state == .visible && !comment.isPending && !comment.isHidden
    }

    /// Unhide: whatever became of the comment since.
    public func canUnhide(_ comment: SiteComment) -> Bool { canManage && comment.isHidden }

    /// Pin and Unpin: a comment of the thread itself, never a reply or a hidden one.
    public func canPin(_ comment: SiteComment) -> Bool {
        canHide(comment) && scope == .thread && threads.contains { $0.id == comment.id }
    }

    /// Hide or Unhide, at once and with no confirmation: the other one undoes it.
    public func setHidden(_ hides: Bool, _ comment: SiteComment) {
        guard hides ? canHide(comment) : canUnhide(comment), let place = position(of: comment.id) else { return }
        let id = comment.id
        Haptic.close.play()
        let (was, wasPages) = (threads[place.thread], loadedReplyPages[id])
        // The thread under the hidden list reads again when it closes, whatever changed here.
        if scope == .hidden { lostRows = true }
        withAnimation(SiteCommentsMotion.reflow) {
            if scope == .thread {
                remove(id)
                hiddenCount += 1
            } else if hides || (place.reply != nil && threads[place.thread].root.isHidden) {
                // Inside a hidden comment every reply stays with it.
                update(id) { $0.isHidden = hides }
            } else {
                remove(id)
            }
        }
        act(.hide, hides, id, signpost: Signposts.commentsHide, failure: hides ? SiteCommentsWording.couldNotHide : SiteCommentsWording.couldNotChange) { model in
            // Read here, not kept as this phone's own post: a read without it is right.
            model.ownPosts = model.ownPosts.filter { $0.key != id && $0.value.parentID != id }
            guard model.scope == .hidden else { return }
            if hides { model.refreshWindow() } else if model.threads.isEmpty { model.loadMore() }
        } refused: { model in
            // Back as it was, open replies and all, until the read that follows.
            guard model.scope == .thread, place.reply == nil, model.phase == .thread, model.position(of: id) == nil else { return }
            withAnimation(SiteCommentsMotion.reflow) { model.threads.insert(was, at: min(place.thread, model.threads.count)) }
            model.loadedReplyPages[id] = wasPages
        }
    }

    /// Pin puts the comment first, in place of any other; Unpin lets it go back to its place.
    public func setPinned(_ pins: Bool, _ comment: SiteComment) {
        guard canPin(comment), let index = threads.firstIndex(where: { $0.id == comment.id }) else { return }
        Haptic.selection.play()
        withAnimation(SiteCommentsMotion.reflow) {
            for other in threads.indices where threads[other].root.isPinned { threads[other].root.isPinned = false }
            if pins {
                threads[index].root.isPinned = true
                threads.insert(threads.remove(at: index), at: 0)
            }
        }
        if pins { scroll(to: comment.id, atTop: true) }
        act(.pin, pins, comment.id, signpost: Signposts.commentsPin,
            failure: pins ? SiteCommentsWording.couldNotPin : SiteCommentsWording.couldNotChange) { model in
            // Its place among the others is the server's to say.
            if !pins { model.refreshWindow() }
        }
    }

    /// Sends an owner's act. It is not one of `run`'s: closing the sheet does not take it back.
    private func act(
        _ act: CommentOwnerAct, _ on: Bool, _ id: UUID, signpost: StaticString, failure line: String,
        after: @escaping @MainActor (SiteCommentsModel) -> Void, refused: @escaping @MainActor (SiteCommentsModel) -> Void = { _ in }
    ) {
        ownerActs += 1
        // What is being read now may hold the comment as it was: it is read again after the act.
        if windowTask != nil || isReadingPages { refreshWindow() }
        let (asker, writer, writerNow) = (accountKey, ownAccountID(), ownAccountID)
        let (previous, late) = (actsQueue.last, onLateFailure)
        actsQueue.last = Task { [weak self, client, claims] in
            await previous?.value
            let interval = Signposts.signposter.beginInterval(signpost, id: Signposts.signposter.makeSignpostID())
            var failure: SiteCommentsActionError?, count = 0
            // Only as the account that tapped.
            if writerNow() == writer {
                do throws(SiteCommentsActionError) { count = try await client.setOwnerAct(act, on, comment: id) } catch { failure = error }
            } else {
                failure = .server
            }
            Signposts.signposter.endInterval(signpost, interval)
            // Refused: the claim may have ended meanwhile.
            if failure == .server { _ = await claims?.refresh() }
            self?.ownerActs -= 1
            guard let self, !self.isClosed else {
                if failure != nil, writerNow() == writer { late?(line) }
                return
            }
            if self.ownerActs == 0, self.windowDirty || self.windowTask != nil || self.isReadingPages { self.refreshWindow() }
            guard self.accountKey == asker else { return self.refreshWindow() }
            if failure != nil { refused(self) }
            guard let failure else {
                if self.ownerActs == 0, self.scope == .thread { withAnimation(SiteCommentsMotion.quick) { self.hiddenCount = count } }
                self.onHiddenChanged?(count)
                return after(self)
            }
            self.onHiddenChanged?(nil)
            self.refreshWindow()
            if case .changed(let change) = failure { return self.apply(change) }
            self.show(toast: Self.message(failure, else: line))
        }
    }

    /// A page that was asked for and is not on screen yet.
    private var isReadingPages: Bool { isLoadingMore || !loadingReplies.isEmpty || phase == .loading }

    /// Slow Mode, Turn Off Comments, Turn On Comments.
    func setMode(_ mode: SiteClaim.Mode) {
        guard !isChangingMode, let claims, let claim = ownClaim else { return }
        Haptic.selection.play()
        isChangingMode = true
        Task { [weak self] in
            let interval = Signposts.signposter.beginInterval(Signposts.commentsOwnerMode, id: Signposts.signposter.makeSignpostID())
            var changed = true
            do throws(SiteClaimError) { _ = try await claims.setMode(mode, of: claim) } catch { changed = false }
            Signposts.signposter.endInterval(Signposts.commentsOwnerMode, interval)
            guard let self else { return }
            self.isChangingMode = false
            guard !self.isClosed else { return }
            guard changed else {
                self.modeFailed = true
                return
            }
            switch (mode, self.phase) {
            case (.off, _): self.show(.failure(.off(.optedOut)))
            case (_, .off): await self.load()
            default: break
            }
        }
    }

    /// This Is My Site, or Your Site: the claim screen, after the sign-in it needs.
    func openClaim() {
        guard let claims, claimSheet == nil else { return }
        guard isSignedIn else { return onNeedsPassport(.claim) }
        claimSheet = SiteClaimSheet(model: SiteClaimModel(host: host, claims: claims, startsNew: true), managed: canManage)
    }

    /// The claim screen closed. A site gained or let go there changes the thread's first line,
    /// and what its owner had set.
    func claimClosed(_ sheet: SiteClaimSheet?) {
        guard let sheet, sheet.managed != canManage else { return }
        if case .off = phase { Task { await load() } } else { refreshWindow() }
    }

    /// The hidden row: what the site's owner hid, with everything a comment has. It is this
    /// sheet's own list over another read.
    func openHidden(at target: UUID? = nil) {
        guard hiddenList == nil, scope == .thread, phase == .thread else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.commentsHidden, id: signposter.makeSignpostID())
        let list = SiteCommentsModel(host: host, account: account, client: HiddenSiteComments(
            base: client, isReadOnly: isReadOnly, mentionsOn: mentionsOn, acts: actsQueue
        ), openAt: target, scope: .hidden, now: now)
        list.actsQueue = actsQueue
        (list.claims, list.ownAccountID, list.isDeleting, list.isBlocked) = (claims, ownAccountID, isDeleting, isBlocked)
        (list.mentionFriends, list.mentionCounts) = (mentionFriends, mentionCounts)
        (list.onNeedsPassport, list.onSendInMessages, list.onOpenPassport) = (onNeedsPassport, onSendInMessages, onOpenPassport)
        (list.onAddFriend, list.onMessageFriend, list.prepareMessageFriend) = (onAddFriend, onMessageFriend, prepareMessageFriend)
        (list.friendConversation, list.onBlock, list.makePerson) = (friendConversation, onBlock, makePerson)
        // The thread comes back at its own place: the comment is not in it.
        list.onOpenLink = { [weak self] url, comment in self?.onOpenLink(url, comment) }
        list.onDone = { [weak self] in self?.hiddenList = nil }
        list.onFirstShown = { signposter.endInterval(Signposts.commentsHidden, interval) }
        list.onHiddenChanged = { [weak self] count in
            if let self, let count, self.ownerActs == 0 { withAnimation(SiteCommentsMotion.quick) { self.hiddenCount = count } }
        }
        // A comment put back, or deleted, reported or answered there, is read again here.
        list.onClosed = { [weak self, weak list] in
            guard let self, let list, list.lostRows || list.didEmpty else { return }
            guard list.ownerActs > 0 else { return self.refreshWindow() }
            // Closed with an act on its way: the read waits for it.
            self.ownerActs += 1
            Task { [weak self, acts = self.actsQueue] in
                await acts.settled()
                self?.ownerActs -= 1
                self?.refreshWindow()
            }
        }
        list.onLateFailure = { [weak self] line in self?.show(toast: line) }
        hiddenList = SiteCommentsHiddenList(model: list)
    }

    /// A row left this list here (put back, deleted, reported, its author blocked).
    @ObservationIgnored private var lostRows = false

    /// The hidden list has nothing (more) to show: it closes.
    var didEmpty: Bool { scope == .hidden && phase == .thread && threads.isEmpty && !hasMore && ownerActs == 0 }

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
    /// blocked or unblocked accounts trigger a window re-read (window re-read, lead decision).
    public func friendsChanged(blocksChanged: Set<String> = []) {
        hiddenList?.model.friendsChanged(blocksChanged: blocksChanged)
        refreshFriends()
        readCounts()
        let blockedNow = Set(mentionFriends().filter(\.isBlocked).map { $0.id.lowercased() })
        let friendBlockChanges = knownBlockedFriends.map { $0.symmetricDifference(blockedNow) } ?? []
        knownBlockedFriends = blockedNow
        let changed = Set(blocksChanged.map { $0.lowercased() }).union(friendBlockChanges)
        guard !changed.isEmpty else { return }
        refreshWindow()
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
            self.refreshWindow()
        }
    }

    /// A Remove My Name completed elsewhere (such as Passport or Messages) and reached this sheet
    /// (`MessagesService.readCommentNameRemovals`): drops that account's mention provisionally and
    /// re-reads the loaded window (window re-read, lead decision).
    public func nameRemoved(from id: UUID, account: String) {
        guard !isClosed else { return }
        hiddenList?.model.nameRemoved(from: id, account: account)
        let account = account.lowercased()
        if let existing = comment(id), existing.mentions.contains(where: { $0.accountID.lowercased() == account }) {
            withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) {
                update(id) { $0.mentions.removeAll { $0.accountID.lowercased() == account } }
            }
        }
        refreshWindow()
    }

    // MARK: Window re-read and pending Deletes

    /// Bumps the generation counter and coalesces a window re-read so a burst of events causes one
    /// read; failed reads retry with backoff until answered (window re-read, lead decision).
    func refreshWindow() {
        guard !isClosed, didStartLoad, phase == .thread || phase == .loading else { return }
        windowGeneration += 1
        windowDirty = true
        windowSleep?.cancel()
        // An owner's act on its way starts the read as it ends (`act`).
        guard windowTask == nil, ownerActs == 0 else { return }
        windowTask = Task { [weak self] in
            await self?.runWindowLoop()
            self?.windowTask = nil
        }
    }

    private func runWindowLoop() async {
        var wait = restoreRetry
        while !isClosed, windowDirty {
            guard phase == .thread || phase == .loading else { windowDirty = false; return }
            let gen = windowGeneration
            windowDirty = false
            let plan = makeWindowPlan()
            let fetched = await SiteCommentsWindow.fetch(plan, client: client)
            guard !isClosed else { return }
            if gen != windowGeneration { wait = restoreRetry; continue }
            switch fetched {
            case .off(let off):
                spinner?.cancel()
                applyFirstPage(.failure(.off(off)))
                onFirstShown?()
                onFirstShown = nil
                return
            case .offReadNeeded, .failed:
                // Route contradictory `.off` answers (e.g. replies answering off while the
                // top-level read succeeds) through the backoff loop, keeping displayed rows until
                // a definitive top-level answer arrives (Codex round 57, item 3).
                windowDirty = true
                let retrySleep = sleepForRetry
                let sleep = Task { await retrySleep(wait) }
                windowSleep = sleep
                await sleep.value
                windowSleep = nil
                guard !isClosed else { return }
                wait = gen != windowGeneration ? restoreRetry : min(wait * 2, FixedChoices.commentRestoreRetryCap)
            case .fetched(let raw):
                let ctx = pageContext(authors: raw.authorIDs, ids: raw.commentIDs, blockedFriends: plan.blockedFriends)
                let built = await SiteCommentsWindow.build(raw: raw, plan: plan, context: ctx, previous: threads)
                guard !isClosed else { return }
                if gen != windowGeneration { wait = restoreRetry; continue }
                // Read before the server had a hide or a pin still on its way: it would undo it
                // on screen. The act's answer reads again.
                guard ownerActs == 0 else {
                    windowDirty = true
                    return
                }
                let trackedIDs = raw.commentIDs.union(ownPosts.keys).union(ownPosts.values.compactMap(\.parentID))
                if trackedIDs.contains(where: { isPendingDelete($0) && !ctx.deleting.contains($0) }) { windowDirty = true; continue }
                wait = restoreRetry
                applyWindow(built)
            }
        }
    }

    private func makeWindowPlan() -> SiteCommentsWindow.Plan {
        var replyPlans: [UUID: SiteCommentsWindow.ReplyPlan] = [:]
        var allowedSnapshotParents: Set<UUID> = []
        for thread in threads {
            let isCardOnly = !thread.didLoadReplies && !loadingReplies.contains(thread.id) && thread.posted.isEmpty
                && cardPin.replyID.map { id in thread.replies.contains { $0.id == id } } == true
            // Only keep a parent snapshot if it was already showing replies before leaving the window (tier 1, ea8127d8d).
            if (thread.didLoadReplies && thread.isExpanded)
                || (snapshotParentIDs.contains(thread.id) && thread.isExpanded)
                || (thread.isExpanded && !thread.posted.isEmpty)
            {
                allowedSnapshotParents.insert(thread.id)
            }
            // A card-pinned reply alone under a single-reply parent has not loaded its replies list (tier 1, ea8127d8d).
            guard thread.didLoadReplies || (!isCardOnly && thread.isExpanded && thread.earlierReplies == 0) else { continue }
            replyPlans[thread.id] = .init(pages: max(1, loadedReplyPages[thread.id] ?? 1), exhausted: thread.didLoadReplies && !thread.hasMoreReplies)
        }
        if let failedThread = failedPost?.thread {
            replyPlans[failedThread] = .init(pages: max(1, loadedReplyPages[failedThread] ?? 1), exhausted: true)
        }
        // The hidden list's replies come with its own pages, never from the thread's.
        for thread in threads where thread.onlyHidden { replyPlans[thread.id] = nil }
        let activeTarget = scope == .hidden ? nil : cardTarget ?? openAt.map { .init(id: $0, marks: true) } ?? startAt.map { .init(id: $0, marks: false) }
        return .init(
            host: host, topPages: max(1, loadedTopPages), topExhausted: loadedTopPages > 0 && !hasMore,
            replyPlans: replyPlans, expandedIDs: Set(threads.filter(\.isExpanded).map(\.id)),
            allowedSnapshotParents: allowedSnapshotParents,
            cardTarget: activeTarget, account: account, ownAccountID: ownAccountID()?.lowercased(),
            blockedFriends: blockedFriendIDs
        )
    }

    private func applyWindow(_ built: SiteCommentsWindow.Built) {
        let wasLoading = phase == .loading
        if wasLoading { spinner?.cancel() }
        // Drop local own posts once a window read contains their id or shows their parent gone (Codex round 55, items 1–3).
        ownPosts = ownPosts.filter { !built.dropsOwnPost($0.value) }
        let (updated, present, snapshots) = SiteCommentsWindow.finalizeWindow(
            built, current: threads, currentSnapshotParents: snapshotParentIDs, context: pageContext()
        )
        for (id, post) in ownPosts {
            if let parentID = post.parentID, built.readRootIDs.contains(parentID), !isPendingDelete(parentID),
               let freshParent = updated.first(where: { $0.id == parentID })?.root { ownPosts[id]?.parent = freshParent }
        }
        hiddenDeletes.formUnion(built.hiddenByDelete)
        let (mentionsChanged, readOnlyChanged) = (built.mentionsOn != mentionsOn, built.isReadOnly != isReadOnly)
        if mentionsChanged { mentionsOn = built.mentionsOn }
        let changed = built.changed || updated != threads || wasLoading
        let previousIDs = changed ? threads.map(\.id) : nil
        withAnimation(wasLoading ? SiteCommentsMotion.arrive : SiteCommentsMotion.quick) {
            if wasLoading { replacesPreviousState = false }
            (showsSpinner, phase, hasMore, nextCursor, loadedTopPages) = (false, .thread, built.topNext != nil, built.topNext, built.topPages)
            if changed { threads = updated }
            // A hide or pin still on its way counted itself already; its answer has the count.
            if isClaimed != built.isClaimed { isClaimed = built.isClaimed }
            if ownerActs == 0, hiddenCount != built.hiddenCount { hiddenCount = built.hiddenCount }
            if readOnlyChanged {
                isReadOnly = built.isReadOnly
                if built.isReadOnly { replyTarget = nil }
            }
            if let target = replyTarget, !threads.contains(where: { $0.id == target.thread }) { replyTarget = nil }
        }
        if let previousIDs {
            previousWindowThreadIDs = previousIDs
            windowVersion += 1
        }
        loadedReplyPages = built.replyPages.filter { id, _ in threads.contains { $0.id == id } }
        (cardPin, snapshotParentIDs) = (built.cardPin, snapshots)
        windowReadsForTesting += 1
        applyCardOutcome(built.cardOutcome)
        if let failed = failedPost, present.contains(failed.id), let shown = comment(failed.id), !shown.isPending {
            if let parentID = failed.thread, let idx = threads.firstIndex(where: { $0.id == parentID }) { threads[idx].isExpanded = true }
            reconcileFailedPost(failed.id)
        }
        if wasLoading || mentionsChanged || readOnlyChanged { friendsChanged() }
        if let shown = onFirstShown { onFirstShown = nil; shown() }
        if (threads.isEmpty || (!built.lastTopPageHadVisible && !built.exhaustedEmptyBudget)), hasMore { loadMore() }
    }

    /// Returns the thread ID to anchor at the top after a window replacement when rows above the
    /// first visible thread changed (or the first visible thread was removed), or nil when no
    /// scroll adjustment is needed.
    nonisolated static func windowScrollAnchor(
        previous: [UUID],
        current: [SiteCommentThread],
        visible: Set<UUID>
    ) -> UUID? {
        guard !visible.isEmpty,
              let oldIndex = previous.firstIndex(where: { visible.contains($0) })
        else { return nil }
        let anchorID = previous[oldIndex]
        if let newIndex = current.firstIndex(where: { $0.id == anchorID }) {
            let prefixChanged = oldIndex != newIndex
                || !zip(previous.prefix(oldIndex), current.prefix(newIndex)).allSatisfy { $0 == $1.id }
            return prefixChanged ? anchorID : nil
        }
        return current.first(where: { visible.contains($0.id) })?.id
    }

    /// Reconciles a failed Post when a window or page read finds its id stored on the server:
    /// clears the failed state and the matching retry draft (window re-read, lead decision).
    private func reconcileFailedPost(_ id: UUID) {
        guard let failed = failedPost, failed.id == id else { return }
        failedPost = nil
        let destination = postDestination()
        let current = postedDraft
        let eligibleIDs = Set(eligibleFriends.map(\.accountID))
        let expectedMentions = failed.mentions.filter { eligibleIDs.contains($0.accountID) }
        let matchesRetryDraft = current.body == failed.text
            && (current.mentions == failed.mentions || current.mentions == expectedMentions)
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

    private func isAuthorHidden(_ comment: SiteComment) -> Bool {
        guard comment.state != .deleted, let author = comment.authorID?.lowercased() else { return false }
        if isBlocked(author) { return true }
        return mentionFriends().contains { $0.id.lowercased() == author && $0.isBlocked }
    }

    private func isPendingDelete(_ id: UUID) -> Bool {
        if settledDeletes.contains(id) {
            if !isDeleting(id) { settledDeletes.remove(id) }
            return hiddenDeletes.contains(id)
        }
        return hiddenDeletes.contains(id) || isDeleting(id)
    }

    private func ownComment(_ comment: SiteComment, clearLikes: Bool = false) -> SiteComment {
        SiteCommentsWindow.ownComment(comment, account: account, ownID: ownAccountID()?.lowercased(), clearLikes: clearLikes)
    }

    private func hideForDelete(_ id: UUID, at place: (thread: Int, reply: Int?)) {
        guard let stored = comment(id) else { return }
        lostRows = true
        if place.reply == nil, stored.replyCount > 0 || !threads[place.thread].replies.isEmpty {
            withAnimation(SiteCommentsMotion.inPlace) { threads[place.thread].root = SiteCommentsWindow.deletedPlaceholder(from: stored) }
        } else {
            withAnimation(SiteCommentsMotion.reflow) { remove(id) }
        }
    }

    /// Messages' pending-delete set changed (`MessagesService.commentsDeleting`): hides any
    /// already-loaded row in `ids` locally while pending. Outcomes are never inferred from this
    /// set emptying; confirmations and refusals arrive on their own durable streams.
    public func deletingChanged(_ ids: Set<UUID>) {
        guard !isClosed else { return }
        hiddenList?.model.deletingChanged(ids)
        settledDeletes.formIntersection(ids)
        for id in ids where !settledDeletes.contains(id) {
            guard let place = position(of: id), let stored = comment(id), stored.state != .deleted, !stored.isPending else { continue }
            hiddenDeletes.insert(id)
            hideForDelete(id, at: place)
        }
    }

    /// Messages' Delete was confirmed by the server (`MessagesService.readCommentDeleteConfirmations`):
    /// hides any still-loaded row provisionally and re-reads the loaded window (window re-read, lead decision).
    public func deleteConfirmed(_ id: UUID) {
        guard !isClosed else { return }
        hiddenList?.model.deleteConfirmed(id)
        hiddenDeletes.remove(id)
        activeDeletes[id] = nil
        handledDeleteRefusals.remove(id)
        if isDeleting(id) { settledDeletes.insert(id) }
        if failedPost?.id == id { failedPost = nil }
        ownPosts[id] = nil
        if deletingTarget == id { deletingTarget = nil }
        if cardTarget?.id == id { (cardTarget, cardPin) = (nil, .init()) }
        if let place = position(of: id), comment(id)?.state != .deleted { hideForDelete(id, at: place) }
        refreshWindow()
    }

    /// Clear History discarded pending Deletes: release hiding and re-read (Codex round 53, item 3).
    public func deletesCancelled(_ ids: [UUID]) {
        guard !isClosed, !ids.isEmpty else { return }
        hiddenList?.model.deletesCancelled(ids)
        for id in ids {
            hiddenDeletes.remove(id); activeDeletes[id] = nil; handledDeleteRefusals.remove(id)
            if deletingTarget == id { deletingTarget = nil }
            if isDeleting(id) { settledDeletes.insert(id) }
        }
        refreshWindow()
    }

    /// Messages' repeated Delete was refused (`MessagesService.readCommentDeleteRefusals`): clears
    /// pending-delete hiding and re-reads the loaded window, showing "Couldn't delete." once if
    /// this sheet hid it or opened at it (window re-read, lead decision).
    @discardableResult public func deleteRefused(_ id: UUID) -> Bool {
        guard !isClosed else { return false }
        hiddenList?.model.deleteRefused(id)
        if handledDeleteRefusals.remove(id) != nil {
            refreshWindow()
            return false
        }
        let wasHidden = hiddenDeletes.remove(id) != nil
        let wasActive = activeDeletes.removeValue(forKey: id) != nil
        let isTarget = deletingTarget == id
        if isTarget { deletingTarget = nil }
        if isDeleting(id) { settledDeletes.insert(id) }
        let shouldShow = wasHidden || wasActive || isTarget
        refreshWindow()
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
        if ownPosts[id] != nil { change(&ownPosts[id]!.comment) }
        for key in ownPosts.keys where ownPosts[key]?.parentID == id {
            if var parent = ownPosts[key]?.parent { change(&parent); ownPosts[key]?.parent = parent }
        }
        guard let (thread, reply) = position(of: id) else { return }
        if let reply { change(&threads[thread].replies[reply]) } else { change(&threads[thread].root) }
    }

    private func remove(_ id: UUID) {
        guard let (thread, reply) = position(of: id) else { return }
        lostRows = true
        if let reply {
            threads[thread].replies.remove(at: reply)
            threads[thread].posted.remove(id)
            threads[thread].root.replyCount = max(0, threads[thread].root.replyCount - 1)
            if threads[thread].root.replyCount == 0 { threads[thread].isExpanded = false }
            dropEmptyGroups()
        } else {
            threads.remove(at: thread)
            if replyTarget?.thread == id { replyTarget = nil }
        }
    }

    /// The hidden list shows a comment that is not hidden only over its hidden replies.
    private func dropEmptyGroups() {
        threads.removeAll { $0.onlyHidden && !$0.root.isHidden && $0.replies.isEmpty }
    }

    /// Brings a comment into view.
    public func scroll(to id: UUID, atTop: Bool = false, reply: UUID? = nil) {
        scrollTarget = (id, atTop, (scrollTarget?.request ?? 0) + 1, reply)
    }

    /// One line over the list's foot for `FixedChoices.toastDuration`; a newer one replaces it.
    public func show(toast message: String) {
        // Seen where the person is: over the hidden list while it is up.
        if let hiddenList { return hiddenList.model.show(toast: message) }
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
