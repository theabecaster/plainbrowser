import BrowserCore
import Foundation
import MessagesCore

// Plain Team (docs/research/team-friend-design.md §6.2, §18): which account it is on this
// server, whether its key is still the shipped one, and the person's typed bodies to it.
extension MessagesService {
    /// Whether `accountID` is Plain Team's account on this server.
    public func isPlainTeam(_ accountID: String) -> Bool {
        guard let anchor = plainTeamAnchor else { return false }
        return anchor.accountID == accountID.lowercased()
    }

    /// Whether Plain Team's pinned account key is the one the app ships (§6.2). False before the
    /// key is known and after it changed: its messages then show as plain text, with no card and
    /// no byline, and nothing is sent to it.
    public func plainTeamTrusted() async -> Bool {
        await readPlainTeamTrust() == true
    }

    /// Reads Plain Team's pinned key from the store, keeps whether it is the shipped one in
    /// `plainTeamTrust` (the one value the list and every chat read), and returns it. Nil: no key
    /// pinned yet, or no Plain Team on this server. A read for an account that left, or older than
    /// a read already kept, changes nothing (Codex, 2026-12-16).
    @discardableResult
    func readPlainTeamTrust() async -> Bool? {
        guard let anchor = plainTeamAnchor else { return nil }
        plainTeamTrustTickets += 1
        let ticket = plainTeamTrustTickets
        let account = self.account.account?.id
        let pinned = await backend.plainTeamAccountKey()
        guard account == self.account.account?.id, ticket > plainTeamTrustKept else { return plainTeamTrust }
        plainTeamTrustKept = ticket
        let trusted = pinned.map { !anchor.accountKey.isEmpty && $0 == anchor.accountKey }
        if plainTeamTrust != trusted { plainTeamTrust = trusted }
        return trusted
    }

    /// Queues a typed body for Plain Team (`TeamBodies`); returns its client id. Only to the
    /// trusted account: a caller checks `plainTeamTrusted` first, and this checks again.
    /// `stillWanted` is asked after the trust check, right before the body is queued: a
    /// withdrawal or a closed chat meanwhile sends nothing.
    public func sendTeamBody(
        _ body: Data, conversationID: String, clientID: String? = nil, stillWanted: @MainActor () -> Bool = { true }
    ) async throws -> String {
        guard await plainTeamTrusted(), stillWanted() else { throw MessagesError.notAllowed }
        return try await backend.sendTeamBody(body, conversationID: conversationID, clientID: clientID)
    }

    /// Plain Team's picture where the extensions draw it (a notification): the app icon in use,
    /// as a PNG. Its chats in the app draw the icon themselves.
    public func setPlainTeamPicture(_ png: Data?) async {
        guard plainTeamAnchor != nil else { return }
        await backend.setPlainTeamPicture(png)
    }

    /// Whether `conversationID` is the DM with Plain Team: nothing typed goes there as a message.
    public func isPlainTeamChat(_ conversationID: String) -> Bool {
        conversations.first { $0.id == conversationID }.map { $0.kind == .dm && ($0.peer.map { isPlainTeam($0.id) } ?? false) } ?? false
    }

    /// Where each of `clientIDs` stands; an id this device does not know is missing.
    public func teamSendStates(_ clientIDs: [String]) async -> [String: TeamSendState] { await backend.teamSendStates(clientIDs) }

    /// The cloud provider while the server lets cloud answers run (§8.6), else nil. Kept as the
    /// last read, for the next chat's first frame.
    public func teamAssist() async -> TeamAssistOffer? {
        let account = self.account.account?.id
        let offer = await backend.teamAssist()
        // Kept only for the account it was read for.
        if account == self.account.account?.id { lastTeamAssist = .some(offer) }
        return offer
    }

    /// Reads Plain Team's pinned key from the store and keeps whether it is the shipped one
    /// (`plainTeamTrust`). `list`: the conversations about to show; nothing to read while none of
    /// them is Plain Team's.
    func refreshPlainTeamTrust(then list: [ConversationSummary]) {
        guard plainTeamAnchor != nil, list.contains(where: { $0.kind == .dm && $0.peer.map { isPlainTeam($0.id) } == true }) else { return }
        Task { await readPlainTeamTrust() }
    }

    /// The help log's file for an account: inside Messages' folder, so leaving the account erases it.
    public func teamHelpLogURL(account: String) -> URL? {
        teamHelpDirectory?.appending(path: "\(account.lowercased()).json")
    }

    /// The engine's event for a delete of the chat, here or on another phone. The log's owner ends
    /// every lease from before the delete and the service closes those chats; a chat made before
    /// the delete and still opening is refused by the gate and ends by itself
    /// (`TeamLogGate.chatDeleted`), and a chat made since stays open, also when the event comes
    /// late (Codex r30). While the engine cannot say, every chat closes (reviews r24, r25). A chat from before
    /// the delete saves nothing meanwhile: a write lands only while no erase is owed. Then the log
    /// is erased.
    func teamChatDeleted() {
        guard let id = account.account?.id, let url = teamHelpLogURL(account: id) else {
            onTeamChatCleared?(nil)
            return
        }
        let retries = teamHelpEraseRetries
        let close = teamChatCloser
        let closeAll: @MainActor @Sendable () -> Void = { [weak self] in self?.onTeamChatCleared?(nil) }
        inTeamLog { [backend] log in
            switch await backend.teamHelpEraseState() {
            case .owed(let token):
                let ended = await log.deleted(url, through: token)
                await close(ended)
            case .none:
                // Erased already (a launch or sign-in ran it): its steps ended every older lease.
                break
            case .unknown:
                await log.deleted(url)
                await closeAll()
            }
            await log.eraseIfOwed(url, retries: retries, close: close)
        }
    }

    /// The chat with Plain Team was deleted, here or on another phone (the engine's
    /// `teamHelpEraseOwed`): this account's help log is erased by its one owner (`teamLog`), one
    /// sequence per delete (review r25). "Deleting it removes it from all your devices"
    /// (docs/privacy.md). A step that cannot finish is tried again while the account stays
    /// (`teamHelpEraseRetries`); the next launch or delete starts it again.
    func eraseTeamHelpIfOwed() {
        // Not ready (signing in): the account's next ready asks again.
        guard let id = account.account?.id, let url = teamHelpLogURL(account: id) else { return }
        let retries = teamHelpEraseRetries
        let close = teamChatCloser
        inTeamLog { log in await log.eraseIfOwed(url, retries: retries, close: close) }
    }

    /// Drops the answers' signed envelopes older than 30 days from this account's help log, also
    /// when its chat is never opened again (the evidence of other messages goes the same day).
    func expireTeamEvidence() {
        guard let id = account.account?.id, let url = teamHelpLogURL(account: id) else { return }
        onTeamEvidenceExpiry?()
        let turn = teamLog.account
        inTeamLog { await $0.expireEvidence(url, account: turn) }
    }

    /// Closes the help chats holding these leases (an erase step ended them).
    private var teamChatCloser: @MainActor @Sendable (Set<Int>) -> Void {
        { [weak self] leases in self?.onTeamChatCleared?(leases) }
    }

    /// Runs `op` on the help log's owner after every earlier one, in the order the service asked:
    /// a sign-out's `retire` never lands after the next account's erase.
    func inTeamLog(_ op: @escaping @Sendable (TeamLogStore) async -> Void) {
        let log = teamLog
        let previous = teamLogTail
        teamLogTail = Task {
            await previous?.value
            await op(log)
        }
    }
}
