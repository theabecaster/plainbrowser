#if os(iOS) && DEBUG
import BrowserCore
import DesignSystem
import Foundation
import Observation
import SwiftUI
import UIKit

/// A page of a thread, as the server's read answers it (section 11).
nonisolated public struct SiteCommentsPage: Sendable {
    public var comments: [SiteComment]
    public var hasMore: Bool
    /// `read_only`: the list shows, and nobody posts, replies or likes.
    public var isReadOnly: Bool

    public init(comments: [SiteComment], hasMore: Bool = false, isReadOnly: Bool = false) {
        self.comments = comments
        self.hasMore = hasMore
        self.isReadOnly = isReadOnly
    }
}

/// Why a read gave no page.
nonisolated public enum SiteCommentsReadError: Error, Equatable, Sendable {
    case failed(SiteCommentsLoadFailure)
    case off(SiteCommentsOff)
}

/// A like, delete or report that did not go through.
nonisolated public enum SiteCommentsActionError: Error, Sendable {
    case offline, server
}

/// Where Site Comments come from. The prototype's is scripted (`SiteCommentsDesign`); phase 1b's
/// is `CommentsClient`, an actor on its own ephemeral session for reads (section 12).
nonisolated public protocol SiteCommentsClient: Sendable {
    func read(host: String, after: UUID?) async throws(SiteCommentsReadError) -> SiteCommentsPage
    func replies(to parent: UUID, after: UUID?) async throws(SiteCommentsActionError) -> SiteCommentsPage
    /// Posts `comment` (its id is the retry key) and answers the stored comment.
    func post(_ comment: SiteComment, host: String, parent: UUID?) async throws(SiteCommentsPostFailure) -> SiteComment
    /// Answers the server's truth: whether it is liked now, and the count.
    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int)
    func delete(_ comment: UUID) async throws(SiteCommentsActionError)
    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError)
    /// One comment by its id (a card in Messages), with its parent for a reply; nil when it is gone.
    func one(_ comment: UUID, host: String) async -> (comment: SiteComment, parent: SiteComment?)?
}

/// One top-level comment and what the sheet knows of its sub-thread.
nonisolated public struct SiteCommentThread: Identifiable, Equatable, Sendable {
    public var root: SiteComment
    /// The replies loaded so far, oldest first.
    public var replies: [SiteComment] = []
    public var isExpanded = false
    /// More replies exist than are loaded: "More Replies" shows under the last one.
    public var hasMoreReplies = false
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
}

/// The Site Comments sheet's state: one host's thread, the composer and what each action may do.
/// The sheet's data lives here, in memory, and goes when the sheet closes.
@MainActor @Observable public final class SiteCommentsModel {
    public let host: String
    public private(set) var phase = SiteCommentsPhase.loading
    /// The thread is still loading after `SiteCommentsChoices.loadingDelay`.
    public private(set) var showsSpinner = false
    public private(set) var threads: [SiteCommentThread] = []
    public private(set) var hasMore = false
    public private(set) var isReadOnly = false
    public private(set) var account: SiteCommentsAccount

    // The composer.
    public var draft = ""
    /// The comment being replied to: its sub-thread's root and the handle the capsule names.
    public private(set) var replyTarget: (thread: UUID, handle: String)?
    public private(set) var isPosting = false
    public private(set) var postFailure: SiteCommentsPostFailure?
    /// Bumped to put the caret in the field (Reply, a failed post's text coming back).
    public private(set) var focusRequests = 0

    /// A like or a delete that failed, in one line.
    public private(set) var toast: String?
    /// The comment the sheet was opened at (a card in Messages): its ground holds the accent.
    public private(set) var highlighted: UUID?
    /// The shared comment is gone: one line above the thread says so.
    public private(set) var showsGoneNotice = false
    /// Bumped with the comment the list should scroll to (a new post, the shared comment):
    /// `atTop` puts it at the list's top, else it is brought to the middle.
    public private(set) var scrollTarget: (id: UUID, atTop: Bool, request: Int)?
    public var reporting: SiteComment?

    @ObservationIgnored public var onDone: () -> Void = {}
    /// A link in a comment was tapped: the shell opens it in a new tab and closes the sheet.
    @ObservationIgnored public var onOpenLink: (URL) -> Void = { _ in }
    /// A signed-out tap on an action that needs an account: the shell shows the Passport screen.
    @ObservationIgnored public var onNeedsPassport: (SiteCommentsIntent) -> Void = { _ in }
    @ObservationIgnored public var onSendInMessages: (SiteComment) -> Void = { _ in }
    @ObservationIgnored public var onBlock: (String) -> Void = { _ in }
    /// The first answer is on screen: rows, the empty state, a failure or an off state.
    @ObservationIgnored public var onFirstShown: (() -> Void)?

    @ObservationIgnored private let client: any SiteCommentsClient
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var spinner: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var openAt: UUID?
    @ObservationIgnored private let tintHold: Duration

    /// - Parameter openAt: the comment a Messages card named; the sheet opens at it.
    public init(
        host: String, account: SiteCommentsAccount, client: any SiteCommentsClient, openAt: UUID? = nil,
        tintHold: Duration = SiteCommentsChoices.sharedTintHold, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.tintHold = tintHold
        self.host = host
        self.account = account
        self.client = client
        self.openAt = openAt
        self.now = now
    }

    public var currentDate: Date { now() }

    // MARK: What can act (one predicate per action: the buttons, the menu and VoiceOver)

    private var isSignedIn: Bool {
        if case .signedIn = account { true } else { false }
    }

    /// Reply and Like: signed out they lead to sign-in; signed in, while the thread takes writes.
    public var offersWriting: Bool {
        switch account {
        case .signedOut: true
        case .signedIn: !isReadOnly
        case .banned: false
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

    public func canReport(_ comment: SiteComment) -> Bool {
        guard comment.state == .visible, !comment.isOwn, !comment.isPending else { return false }
        if case .banned = account { return false }
        return true
    }

    public func canDelete(_ comment: SiteComment) -> Bool {
        comment.isOwn && isSignedIn && comment.state == .visible && !comment.isPending
    }

    public func canSendInMessages(_ comment: SiteComment) -> Bool {
        guard comment.state == .visible, !comment.isPending, case .signedIn(_, let hasConversations) = account else { return false }
        return hasConversations
    }

    public func canBlock(_ comment: SiteComment) -> Bool {
        isSignedIn && !comment.isOwn && comment.state == .visible && comment.handle != nil
    }

    // MARK: Reading

    public func load() async {
        phase = .loading
        showsSpinner = false
        spinner?.cancel()
        spinner = Task { [weak self] in
            try? await Task.sleep(for: SiteCommentsChoices.loadingDelay)
            guard let self, !Task.isCancelled, self.phase == .loading else { return }
            withAnimation(SiteCommentsMotion.arrive) { self.showsSpinner = true }
        }
        let result: Result<SiteCommentsPage, SiteCommentsReadError>
        do {
            result = .success(try await client.read(host: host, after: nil))
        } catch {
            result = .failure(error)
        }
        spinner?.cancel()
        show(result)
        if case .success = result, let openAt {
            self.openAt = nil
            await open(at: openAt)
        }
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
        // From nothing the state fades in; from another state, the old one leaves first.
        withAnimation(wasLoading ? SiteCommentsMotion.arrive : SiteCommentsMotion.stateLeave) {
            showsSpinner = false
            phase = next
            if case .success(let page) = result {
                threads = page.comments.map(SiteCommentThread.init)
                hasMore = page.hasMore
                isReadOnly = page.isReadOnly
            } else {
                threads = []
                replyTarget = nil
                postFailure = nil
            }
        }
    }

    /// Opens the thread at a shared comment: scrolled to, its ground tinted for a moment. A shared
    /// reply shows under its parent alone, with the rest of the sub-thread one tap above it. A
    /// comment that is gone leaves the thread at its top, with one line saying so.
    private func open(at id: UUID) async {
        if position(of: id) == nil {
            guard let found = await client.one(id, host: host) else {
                showsGoneNotice = true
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
        if let (thread, reply) = position(of: id) { scroll(to: reply == nil ? id : threads[thread].id, atTop: reply != nil) }
        highlighted = id
        Task { [weak self, tintHold] in
            try? await Task.sleep(for: tintHold)
            withAnimation(SiteCommentsMotion.inPlace) { self?.highlighted = nil }
        }
    }

    /// Opens or closes a sub-thread in place; the first opening loads its first replies.
    public func toggleReplies(of id: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        if threads[index].isExpanded {
            withAnimation(SiteCommentsMotion.reflow) { threads[index].isExpanded = false }
            return
        }
        guard threads[index].replies.isEmpty else {
            withAnimation(SiteCommentsMotion.reflow) { threads[index].isExpanded = true }
            return
        }
        Task { await loadReplies(of: id, expanding: true) }
    }

    public func moreReplies(of id: UUID) {
        Task { await loadReplies(of: id, expanding: false) }
    }

    private func loadReplies(of id: UUID, expanding: Bool) async {
        guard let thread = threads.first(where: { $0.id == id }) else { return }
        do throws(SiteCommentsActionError) {
            // Opened at a shared reply: the whole sub-thread takes the lone reply's place.
            let fromStart = thread.earlierReplies > 0
            let page = try await client.replies(to: id, after: fromStart ? nil : thread.replies.last?.id)
            guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
            withAnimation(SiteCommentsMotion.reflow) {
                threads[index].replies = (fromStart ? [] : threads[index].replies) + page.comments
                threads[index].hasMoreReplies = page.hasMore
                threads[index].earlierReplies = 0
                if expanding { threads[index].isExpanded = true }
            }
        } catch {
            show(toast: Self.message(error, else: SiteCommentsWording.message(SiteCommentsLoadFailure.server)))
        }
    }

    // MARK: The composer

    public var charactersLeft: Int { SiteCommentsChoices.bodyLimit - draft.unicodeScalars.count }
    public var showsCounter: Bool { draft.unicodeScalars.count > SiteCommentsChoices.counterFrom }
    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var hasText: Bool { !trimmedDraft.isEmpty }
    public var canPost: Bool { hasText && charactersLeft >= 0 && !isPosting }

    /// Reply on a comment or a reply: the capsule names it, the field takes the caret.
    public func reply(to comment: SiteComment) {
        guard let handle = comment.handle, let (thread, _) = position(of: comment.id) else { return }
        guard isSignedIn else { return onNeedsPassport(.reply(comment.id)) }
        withAnimation(SiteCommentsMotion.quick) {
            replyTarget = (threads[thread].id, handle)
            postFailure = nil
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
        let target = replyTarget
        var replyTo: String?
        if let target, let thread = threads.first(where: { $0.id == target.thread }), thread.root.handle != target.handle {
            replyTo = target.handle
        }
        let pending = SiteComment(handle: handle, isOwn: true, replyTo: replyTo, body: text, created: now(), isPending: true)
        withAnimation(SiteCommentsMotion.reflow) {
            if let target, let index = threads.firstIndex(where: { $0.id == target.thread }) {
                threads[index].replies.append(pending)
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
        scroll(to: pending.id, atTop: target == nil)
        Task {
            do throws(SiteCommentsPostFailure) {
                let stored = try await client.post(pending, host: host, parent: target?.thread)
                withAnimation(SiteCommentsMotion.quick) {
                    update(pending.id) { $0 = stored }
                    isPosting = false
                }
                Haptic.success.play()
            } catch {
                withAnimation(SiteCommentsMotion.reflow) {
                    remove(pending.id)
                    isPosting = false
                    draft = text
                    replyTarget = target
                    postFailure = error
                }
                focusRequests += 1
                Haptic.failed.play()
            }
        }
    }

    // MARK: A comment's actions

    public func toggleLike(_ comment: SiteComment) {
        guard isSignedIn else { return onNeedsPassport(.like(comment.id)) }
        let liked = !comment.isLiked
        Haptic.selection.play()
        withAnimation(SiteCommentsMotion.like) {
            update(comment.id) {
                $0.isLiked = liked
                $0.likeCount = max(0, $0.likeCount + (liked ? 1 : -1))
            }
        }
        Task {
            do throws(SiteCommentsActionError) {
                // The server's answer is the truth (the heart is this phone's memory).
                let answer = try await client.setLiked(liked, comment: comment.id)
                withAnimation(SiteCommentsMotion.like) {
                    update(comment.id) {
                        $0.isLiked = answer.isLiked
                        $0.likeCount = answer.count
                    }
                }
            } catch {
                withAnimation(SiteCommentsMotion.like) {
                    update(comment.id) {
                        $0.isLiked = comment.isLiked
                        $0.likeCount = comment.likeCount
                    }
                }
                show(toast: Self.message(error, else: String(localized: "Couldn't like.")))
            }
        }
    }

    /// Deletes one's own comment, with no confirmation (it affects one item). A reply, or a
    /// comment without replies, goes; a comment with replies stays as "Deleted comment".
    public func delete(_ comment: SiteComment) {
        let before = threads
        Haptic.close.play()
        if let (thread, reply) = position(of: comment.id), reply == nil, threads[thread].root.replyCount > 0 {
            withAnimation(SiteCommentsMotion.inPlace) {
                threads[thread].root.state = .deleted
                threads[thread].root.handle = nil
                threads[thread].root.body = ""
                threads[thread].root.isOwn = false
            }
        } else {
            withAnimation(SiteCommentsMotion.reflow) { remove(comment.id) }
        }
        Task {
            do throws(SiteCommentsActionError) {
                try await client.delete(comment.id)
            } catch {
                withAnimation(SiteCommentsMotion.reflow) { threads = before }
                show(toast: Self.message(error, else: String(localized: "Couldn't delete.")))
            }
        }
    }

    public func report(_ comment: SiteComment) {
        guard isSignedIn else { return onNeedsPassport(.report(comment.id)) }
        reporting = comment
    }

    /// Sends the report. Once the server accepts it, the comment leaves the reporter's view.
    public func sendReport(_ comment: SiteComment, category: SiteCommentReportCategory, note: String) async -> Bool {
        do {
            try await client.report(comment.id, category: category, note: note)
            reporting = nil
            Haptic.success.play()
            withAnimation(SiteCommentsMotion.reflow) { remove(comment.id) }
            return true
        } catch {
            return false
        }
    }

    /// Blocks the author (the Messages block): their comments and replies leave the view.
    public func block(_ comment: SiteComment) {
        guard let handle = comment.handle else { return }
        onBlock(handle)
        withAnimation(SiteCommentsMotion.reflow) {
            threads.removeAll { $0.root.handle == handle }
            for index in threads.indices {
                let before = threads[index].replies.count
                threads[index].replies.removeAll { $0.handle == handle }
                threads[index].root.replyCount -= before - threads[index].replies.count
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
        case .server: other
        }
    }

    private func position(of id: UUID) -> (thread: Int, reply: Int?)? {
        for (index, thread) in threads.enumerated() {
            if thread.id == id { return (index, nil) }
            if let reply = thread.replies.firstIndex(where: { $0.id == id }) { return (index, reply) }
        }
        return nil
    }

    private func update(_ id: UUID, _ change: (inout SiteComment) -> Void) {
        guard let (thread, reply) = position(of: id) else { return }
        if let reply { change(&threads[thread].replies[reply]) } else { change(&threads[thread].root) }
    }

    private func remove(_ id: UUID) {
        guard let (thread, reply) = position(of: id) else { return }
        if let reply {
            threads[thread].replies.remove(at: reply)
            threads[thread].root.replyCount = max(0, threads[thread].root.replyCount - 1)
            if threads[thread].root.replyCount == 0 { threads[thread].isExpanded = false }
        } else {
            threads.remove(at: thread)
        }
    }

    /// Brings a comment into view.
    public func scroll(to id: UUID, atTop: Bool = false) {
        scrollTarget = (id, atTop, (scrollTarget?.request ?? 0) + 1)
    }

    /// One line over the list's foot for `FixedChoices.toastDuration`; a newer one replaces it.
    public func show(toast message: String) {
        toastTask?.cancel()
        withAnimation(SiteCommentsMotion.quick) { toast = message }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.toastDuration)
            guard !Task.isCancelled else { return }
            withAnimation(SiteCommentsMotion.quick) { self?.toast = nil }
        }
    }
}
#endif
