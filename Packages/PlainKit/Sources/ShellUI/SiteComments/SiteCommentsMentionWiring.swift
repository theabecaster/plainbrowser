#if canImport(UIKit)
import FeatureUI
import Foundation
import Messages
import Observation

/// What a live Site Comments sheet learns from Messages and from the tab it was opened over
/// (comment mentions, docs/research/comment-mentions-design.md §1, §2.1 to §2.3, §2.2 step 5):
///
/// - the friends the field may name, this account, the daily counts and the comments whose Delete
///   Messages is still repeating, read from `MessagesService` when the sheet asks;
/// - the page capsule's address: the tab's (the article's with Reader open), set when the sheet
///   opens and again each time the tab commits a new address. `SiteCommentsModel.pageChanged`
///   cleans and checks it (https only, the comment's host, never a private tab);
/// - a change to the friends, the blocks or a DM: the field's people follow and the counts are
///   read again;
/// - a pending Delete that Messages confirmed or refused in the end: confirmations and refusals
///   re-read the sheet's loaded window (window re-read, lead decision), and refusals show
///   "Couldn't delete.".
///   Each sheet reads confirmations and refusals through its own readers, so every open sheet
///   learns each outcome regardless of snapshot coalescing (Codex round 49, items 1 and 2).
///
/// One per open sheet; `stop()` when it closes. Observation only: nothing is read or sent until
/// something changes.
@MainActor final class SiteCommentsMentionWiring {
    /// The tab's address and whether it is private, read inside observation: reading a tab's
    /// `url` here follows it.
    typealias PageSource = @MainActor () -> (url: URL?, isPrivate: Bool)

    private weak var model: SiteCommentsModel?
    private weak var messages: MessagesService?
    private let page: PageSource
    private var isActive = true
    /// What the field's people were last worked out from.
    private var people: People?
    /// This sheet's place in Messages' refusals; nil once it stopped.
    private var refusalReader: UUID?
    /// This sheet's place in Messages' confirmed Deletes; nil once it stopped.
    private var confirmReader: UUID?
    /// This sheet's place in Messages' cancelled pending Deletes; nil once it stopped.
    private var cancelReader: UUID?
    /// This sheet's place in Messages' completed Remove My Name events; nil once it stopped.
    private var nameRemovalReader: UUID?

    /// The friends, the blocks and each DM's last activity: when one changes, the field's people
    /// and the daily counts follow.
    private struct People: Equatable {
        var friends: [Friend]
        var blocked: Set<String>
        var dms: [String: Date]

        @MainActor init(_ messages: MessagesService) {
            friends = messages.friends
            blocked = messages.blockedAccountIDs
            var dms: [String: Date] = [:]
            for summary in messages.conversations where summary.kind == .dm { dms[summary.id] = summary.lastActivity }
            self.dms = dms
        }

        var blockedAccounts: Set<String> {
            Set(blocked.map { $0.lowercased() }).union(friends.filter(\.isBlocked).map { $0.id.lowercased() })
        }
    }

    init(model: SiteCommentsModel, messages: MessagesService, page: @escaping PageSource) {
        self.model = model
        self.messages = messages
        self.page = page
        model.mentionFriends = { [weak messages] in messages?.friends ?? [] }
        model.mentionCounts = { [weak messages] accounts, excluding in
            guard let messages else { return [:] }
            return await messages.commentMentionCounts(for: accounts, excluding: excluding)
        }
        model.ownAccountID = { [weak messages] in messages?.account.account?.id }
        model.isDeleting = { [weak messages] id in messages?.commentsDeleting.contains(id) ?? false }
        model.isBlocked = { [weak messages] account in
            guard let messages else { return false }
            let id = account.lowercased()
            return messages.blockedAccountIDs.contains { $0.lowercased() == id }
                || messages.friends.contains { $0.id.lowercased() == id && $0.isBlocked }
        }
        refusalReader = messages.beginReadingCommentDeleteRefusals()
        confirmReader = messages.beginReadingCommentDeleteConfirmations()
        cancelReader = messages.beginReadingCommentDeleteCancellations()
        nameRemovalReader = messages.beginReadingCommentNameRemovals()
        followPage()
        followPeople()
        followDeleting()
        followRefusals()
        followConfirmations()
        followCancellations()
        followNameRemovals()
    }

    isolated deinit {
        endRefusals()
        endConfirmations()
        endCancellations()
        endNameRemovals()
    }

    /// The sheet closed: nothing more reaches its model.
    func stop() {
        isActive = false
        endRefusals()
        endConfirmations()
        endCancellations()
        endNameRemovals()
    }

    /// Messages keeps nothing more for this sheet to read.
    private func endRefusals() {
        guard let refusalReader else { return }
        self.refusalReader = nil
        messages?.endReadingCommentDeleteRefusals(refusalReader)
    }

    private func endConfirmations() {
        guard let confirmReader else { return }
        self.confirmReader = nil
        messages?.endReadingCommentDeleteConfirmations(confirmReader)
    }

    private func endCancellations() {
        guard let cancelReader else { return }
        self.cancelReader = nil
        messages?.endReadingCommentDeleteCancellations(cancelReader)
    }

    private func endNameRemovals() {
        guard let nameRemovalReader else { return }
        self.nameRemovalReader = nil
        messages?.endReadingCommentNameRemovals(nameRemovalReader)
    }

    private func followPage() {
        guard isActive, let model else { return }
        let current = withObservationTracking { page() } onChange: { [weak self] in
            Task { @MainActor in self?.followPage() }
        }
        // The model keeps its string when the cleaned address is the same (a fragment, a reload).
        model.pageChanged(current.url, isPrivate: current.isPrivate)
    }

    private func followPeople() {
        guard isActive, let model, let messages else { return }
        let now = withObservationTracking { People(messages) } onChange: { [weak self] in
            Task { @MainActor in self?.followPeople() }
        }
        // The sheet's first read works out the people itself.
        if let people, people != now {
            model.friendsChanged(blocksChanged: people.blockedAccounts.symmetricDifference(now.blockedAccounts))
        }
        people = now
    }

    private func followDeleting() {
        guard isActive, let model, let messages else { return }
        let now = withObservationTracking { messages.commentsDeleting } onChange: { [weak self] in
            Task { @MainActor in self?.followDeleting() }
        }
        // Only hides rows while a Delete is pending; outcomes arrive on the confirmation and
        // refusal streams instead of being inferred when this set empties (Codex round 49, items 1
        // and 2).
        model.deletingChanged(now)
    }

    private func followRefusals() {
        guard isActive, let messages, let reader = refusalReader else { return }
        guard let model else { return endRefusals() }
        _ = withObservationTracking { messages.commentDeleteRefusalCount } onChange: { [weak self] in
            Task { @MainActor in self?.followRefusals() }
        }
        // Each sheet that hid the comment puts it back; one that never hid it still records the
        // refusal for in-flight reads. Reading takes nothing from another sheet.
        for id in messages.readCommentDeleteRefusals(reader) { model.deleteRefused(id) }
    }

    private func followConfirmations() {
        guard isActive, let messages, let reader = confirmReader else { return }
        guard let model else { return endConfirmations() }
        _ = withObservationTracking { messages.commentDeleteConfirmCount } onChange: { [weak self] in
            Task { @MainActor in self?.followConfirmations() }
        }
        // Each open sheet drops the comment provisionally and re-reads its loaded window, even if
        // it missed the pending-delete set publication (Codex round 49, item 2; window re-read,
        // lead decision).
        for id in messages.readCommentDeleteConfirmations(reader) { model.deleteConfirmed(id) }
    }

    private func followCancellations() {
        guard isActive, let messages, let reader = cancelReader else { return }
        guard let model else { return endCancellations() }
        _ = withObservationTracking { messages.commentDeleteCancelCount } onChange: { [weak self] in
            Task { @MainActor in self?.followCancellations() }
        }
        // Clear History discarded pending Deletes: release local hiding and re-read (Codex round 53, item 3).
        let cancelled = messages.readCommentDeleteCancellations(reader)
        if !cancelled.isEmpty { model.deletesCancelled(cancelled) }
    }

    private func followNameRemovals() {
        guard isActive, let messages, let reader = nameRemovalReader else { return }
        guard let model else { return endNameRemovals() }
        _ = withObservationTracking { messages.commentNameRemovalCount } onChange: { [weak self] in
            Task { @MainActor in self?.followNameRemovals() }
        }
        // A Remove My Name from Passport or Messages updates open comment sheets right away
        // (independent round 45, item 2).
        for removed in messages.readCommentNameRemovals(reader) {
            model.nameRemoved(from: removed.commentID, account: removed.accountID)
        }
    }
}
#endif
