#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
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

    public var hasMore: Bool { next != nil }

    public init(comments: [SiteComment], next: String? = nil, isReadOnly: Bool = false) {
        self.comments = comments
        self.next = next
        self.isReadOnly = isReadOnly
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
    public var draft = ""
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
    @ObservationIgnored private var failedPost: (id: UUID, text: String, thread: UUID?, replyTo: String?)?
    /// The post on its way: its words go back to the draft if the sheet closes before the answer.
    @ObservationIgnored private var pendingText: String?
    /// Report… on a commenter's card: the comment's report sheet opens once the card has gone.
    @ObservationIgnored private var reportAfterCard: SiteComment?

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
        self.draft = draft
        self.tintHold = tintHold
        self.now = now
    }

    public var currentDate: Date { now() }

    /// The sheet closed: nothing on its way may change the thread, play a haptic or keep the
    /// model alive.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        // A post still on its way: its words are the draft again, so they are not lost if it
        // never arrived (if it did, sending them again answers "You already posted this.").
        if let pendingText, draft.isEmpty { draft = pendingText }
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
        Task {
            guard await onBlock(comment) else {
                shown.card.say(String(localized: "Couldn't block @\(handle)."))
                return
            }
            guard !isClosed else { return }
            hideAuthor(of: comment)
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
        }
    }

    // MARK: Reading

    public func load() async {
        guard !isClosed else { return }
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
        show(result)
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
                threads = page.comments.map(SiteCommentThread.init)
                hasMore = page.hasMore
                nextCursor = page.next
                isReadOnly = page.isReadOnly
            } else {
                threads = []
                hasMore = false
                replyTarget = nil
                postFailure = nil
            }
        }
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
                let new = page.comments.filter { !known.contains($0.id) }
                withAnimation(SiteCommentsMotion.arrive) {
                    self.threads += new.map(SiteCommentThread.init)
                    self.hasMore = page.hasMore
                    self.nextCursor = page.next
                    if page.isReadOnly != self.isReadOnly {
                        self.isReadOnly = page.isReadOnly
                        if page.isReadOnly { self.replyTarget = nil }
                    }
                }
                if new.isEmpty, emptyPagesLeft > 0 { self.loadMore(emptyPagesLeft: emptyPagesLeft - 1) }
            }
        }
    }

    /// Opens the thread at a shared comment: scrolled to, its ground tinted for a moment. A shared
    /// reply shows under its parent alone, with the rest of the sub-thread one tap above it. A
    /// comment that is gone leaves the thread at its top, with one line saying so.
    private func open(at id: UUID, marks: Bool = true) async {
        if position(of: id) == nil {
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
            guard let found else {
                showsGoneNotice = marks
                return
            }
            if let parent = found.parent {
                var thread = threads.first { $0.id == parent.id } ?? SiteCommentThread(root: parent)
                thread.replies = [found.comment]
                thread.isExpanded = true
                thread.earlierReplies = max(0, parent.replyCount - 1)
                threads.removeAll { $0.id == parent.id }
                threads.insert(thread, at: 0)
            } else {
                threads.insert(SiteCommentThread(root: found.comment), at: 0)
            }
        }
        // A shared reply shows with its parent: the parent at the top, the reply right under it.
        if let (thread, reply) = position(of: id) { scroll(to: reply == nil ? id : threads[thread].id, atTop: true, reply: reply == nil ? nil : id) }
        guard marks else { return }
        highlighted = id
        run { [weak self, tintHold] in
            try? await Task.sleep(for: tintHold)
            guard let self, !self.isClosed else { return }
            withAnimation(SiteCommentsMotion.inPlace) { self.highlighted = nil }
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
                    self.threads[index].replies = loaded + page.comments.filter { !known.contains($0.id) } + local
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

    public var charactersLeft: Int { FixedChoices.commentBodyLimit - draft.unicodeScalars.count }
    public var showsCounter: Bool { draft.unicodeScalars.count > FixedChoices.commentCounterFrom }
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
        guard postFailure != nil, !isLimited, failedPost?.text != trimmedDraft else { return }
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
        let text = trimmedDraft
        let target = replyTarget.flatMap { target in threads.contains { $0.id == target.thread } ? target : nil }
        // A reply to a reply names who it answers; a reply to the comment itself does not.
        var replyTo: String?
        var replyToAccount: String?
        if let target, let thread = threads.first(where: { $0.id == target.thread }), thread.root.handle != target.handle {
            replyTo = target.handle
            replyToAccount = target.account
        }
        // The same words to the same place after a failure: the same comment, sent again.
        let retried = failedPost.flatMap {
            $0.text == text && $0.thread == target?.thread && $0.replyTo == replyToAccount ? $0.id : nil
        }
        failedPost = nil
        let pending = SiteComment(
            id: retried ?? client.makeID(), handle: handle, isOwn: true, replyTo: replyTo, body: text, created: now(), isPending: true
        )
        withAnimation(SiteCommentsMotion.reflow) {
            if let target, let index = threads.firstIndex(where: { $0.id == target.thread }) {
                threads[index].replies.append(pending)
                threads[index].posted.insert(pending.id)
                threads[index].root.replyCount += 1
                threads[index].isExpanded = true
            } else {
                threads.insert(SiteCommentThread(root: pending), at: 0)
            }
            draft = ""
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
        run { [weak self] in
            guard let self else { return }
            let result: Result<SiteComment, SiteCommentsPostFailure>
            let interval = Signposts.signposter.beginInterval(Signposts.commentsPost, id: Signposts.signposter.makeSignpostID())
            do throws(SiteCommentsPostFailure) {
                result = .success(try await self.client.post(pending, host: self.host, parent: target?.thread, replyTo: replyToAccount))
            } catch {
                result = .failure(error)
            }
            Signposts.signposter.endInterval(Signposts.commentsPost, interval)
            guard !self.isClosed else { return }
            self.pendingText = nil
            switch result {
            case .success(let stored):
                withAnimation(SiteCommentsMotion.quick) {
                    self.update(pending.id) { $0 = stored }
                    self.isPosting = false
                }
                Haptic.success.play()
            case .failure(let failure):
                self.failedPost = (pending.id, text, target?.thread, replyToAccount)
                withAnimation(SiteCommentsMotion.reflow) {
                    self.remove(pending.id)
                    self.isPosting = false
                    self.draft = text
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
        let generation = generation
        run { [weak self] in
            guard let self else { return }
            var failure: SiteCommentsActionError?
            do throws(SiteCommentsActionError) {
                try await self.client.delete(comment.id)
            } catch {
                failure = error
            }
            guard !self.isClosed, generation == self.generation, let failure else { return }
            // Already gone on the server: what the delete wanted.
            if failure == .changed(.gone) { return }
            withAnimation(keepsPlace ? SiteCommentsMotion.inPlace : SiteCommentsMotion.reflow) {
                if let index = self.threads.firstIndex(where: { $0.id == root }) {
                    if let reply {
                        // A page of replies that arrived meanwhile may hold it already.
                        if !self.threads[index].replies.contains(where: { $0.id == stored.id }) {
                            self.threads[index].replies.insert(stored, at: min(reply, self.threads[index].replies.count))
                            self.threads[index].root.replyCount += 1
                        }
                    } else {
                        // "Deleted comment" turns back into the comment; its sub-thread as it is now.
                        let replyCount = self.threads[index].root.replyCount
                        self.threads[index].root = stored
                        self.threads[index].root.replyCount = replyCount
                    }
                } else if reply == nil {
                    self.threads.insert(removed, at: min(thread, self.threads.count))
                }
            }
            if case .changed(let change) = failure { return self.apply(change) }
            self.show(toast: Self.message(failure, else: String(localized: "Couldn't delete.")))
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
    /// and replies leave the view. A failed block hides nothing (the shell says it failed).
    public func block(_ comment: SiteComment) {
        guard comment.handle != nil else { return }
        Task {
            guard await onBlock(comment), !isClosed else { return }
            hideAuthor(of: comment)
        }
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
