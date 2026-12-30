#if canImport(UIKit)
import FeatureUI
import Foundation
import Messages
import Observation

/// What a live Site Comments sheet learns from Messages and from the tab it was opened over: the people the field may name, the daily
/// counts, the page's address and the outcome of pending Deletes. One per open sheet, with its own readers, so every open sheet learns each
/// outcome. Nothing is read or sent until something changes.
@MainActor final class SiteCommentsMentionWiring {
    /// Read inside observation, which then follows the tab's `url`.
    typealias PageSource = @MainActor () -> (url: URL?, isPrivate: Bool)

    private weak var model: SiteCommentsModel?
    private weak var messages: MessagesService?
    private let page: PageSource
    private var isActive = true
    private var people: People?
    /// This sheet's places in Messages' streams of outcomes; nil once it stopped.
    private var refusalReader: UUID?
    private var confirmReader: UUID?
    private var cancelReader: UUID?
    private var nameRemovalReader: UUID?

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

    func stop() {
        isActive = false
        endRefusals()
        endConfirmations()
        endCancellations()
        endNameRemovals()
    }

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
        // Only hides rows; outcomes arrive on the confirmation and refusal streams, never inferred when this set empties.
        model.deletingChanged(now)
    }

    private func followRefusals() {
        guard isActive, let messages, let reader = refusalReader else { return }
        guard let model else { return endRefusals() }
        _ = withObservationTracking { messages.commentDeleteRefusalCount } onChange: { [weak self] in
            Task { @MainActor in self?.followRefusals() }
        }
        // A sheet that never hid the comment records the refusal too, for reads under way.
        for id in messages.readCommentDeleteRefusals(reader) { model.deleteRefused(id) }
    }

    private func followConfirmations() {
        guard isActive, let messages, let reader = confirmReader else { return }
        guard let model else { return endConfirmations() }
        _ = withObservationTracking { messages.commentDeleteConfirmCount } onChange: { [weak self] in
            Task { @MainActor in self?.followConfirmations() }
        }
        // Even if this sheet missed the pending Delete.
        for id in messages.readCommentDeleteConfirmations(reader) { model.deleteConfirmed(id) }
    }

    private func followCancellations() {
        guard isActive, let messages, let reader = cancelReader else { return }
        guard let model else { return endCancellations() }
        _ = withObservationTracking { messages.commentDeleteCancelCount } onChange: { [weak self] in
            Task { @MainActor in self?.followCancellations() }
        }
        // Clear History discarded pending Deletes.
        let cancelled = messages.readCommentDeleteCancellations(reader)
        if !cancelled.isEmpty { model.deletesCancelled(cancelled) }
    }

    private func followNameRemovals() {
        guard isActive, let messages, let reader = nameRemovalReader else { return }
        guard let model else { return endNameRemovals() }
        _ = withObservationTracking { messages.commentNameRemovalCount } onChange: { [weak self] in
            Task { @MainActor in self?.followNameRemovals() }
        }
        for removed in messages.readCommentNameRemovals(reader) {
            model.nameRemoved(from: removed.commentID, account: removed.accountID)
        }
    }
}
#endif
