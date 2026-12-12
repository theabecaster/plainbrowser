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
/// - a pending Delete that Messages was refused in the end: the comment comes back with
///   "Couldn't delete.". Each sheet reads the refusals through its own reader, so every open
///   sheet that hid the comment learns it, whichever looks first.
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
    /// Whether the initial `commentsDeleting` set has been seeded into the model (Codex round 48,
    /// item 2).
    private var didSeedDeleting = false
    /// This sheet's place in Messages' refusals; nil once it stopped.
    private var refusalReader: UUID?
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
        refusalReader = messages.beginReadingCommentDeleteRefusals()
        nameRemovalReader = messages.beginReadingCommentNameRemovals()
        followPage()
        followPeople()
        followDeleting()
        followRefusals()
        followNameRemovals()
    }

    isolated deinit {
        endRefusals()
        endNameRemovals()
    }

    /// The sheet closed: nothing more reaches its model.
    func stop() {
        isActive = false
        endRefusals()
        endNameRemovals()
    }

    /// Messages keeps nothing more for this sheet to read.
    private func endRefusals() {
        guard let refusalReader else { return }
        self.refusalReader = nil
        messages?.endReadingCommentDeleteRefusals(refusalReader)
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
        if let people, people != now { model.friendsChanged() }
        people = now
    }

    private func followDeleting() {
        guard isActive, let model, let messages else { return }
        let now = withObservationTracking { messages.commentsDeleting } onChange: { [weak self] in
            Task { @MainActor in self?.followDeleting() }
        }
        // Seed the model with the initial pending set so tombstones fire if it empties during the
        // first read, then pass every later observation so the model diffs against its own
        // `previousDeleting` across coalesced changes (Codex round 48, item 2).
        let initial = !didSeedDeleting
        didSeedDeleting = true
        model.deletingChanged(now, initial: initial)
    }

    private func followRefusals() {
        guard isActive, let messages, let reader = refusalReader else { return }
        guard let model else { return endRefusals() }
        _ = withObservationTracking { messages.commentDeleteRefusalCount } onChange: { [weak self] in
            Task { @MainActor in self?.followRefusals() }
        }
        // Each sheet that hid the comment puts it back; one that never hid it has nothing to do.
        // Reading takes nothing from another sheet.
        for id in messages.readCommentDeleteRefusals(reader) { model.deleteRefused(id) }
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
