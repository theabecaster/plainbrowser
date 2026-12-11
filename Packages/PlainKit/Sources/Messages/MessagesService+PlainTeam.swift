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
        guard let anchor = plainTeamAnchor, !anchor.accountKey.isEmpty, let pinned = await backend.plainTeamAccountKey() else { return false }
        return pinned == anchor.accountKey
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

    /// Whether `conversationID` is the DM with Plain Team: nothing typed goes there as a message.
    public func isPlainTeamChat(_ conversationID: String) -> Bool {
        conversations.first { $0.id == conversationID }.map { $0.kind == .dm && ($0.peer.map { isPlainTeam($0.id) } ?? false) } ?? false
    }

    /// Where each of `clientIDs` stands; an id this device does not know is missing.
    public func teamSendStates(_ clientIDs: [String]) async -> [String: TeamSendState] { await backend.teamSendStates(clientIDs) }

    /// The cloud provider and its processor while the server lets cloud answers run for this App
    /// Store storefront (§8.6, §10.7), else nil.
    public func teamAssist(storefront: String?) async -> TeamAssistOffer? { await backend.teamAssist(storefront: storefront) }

    /// The help log's file for an account: inside Messages' folder, so leaving the account erases it.
    public func teamHelpLogURL(account: String) -> URL? {
        teamHelpDirectory?.appending(path: "\(account.lowercased()).json")
    }

    /// The chat with Plain Team was deleted on another phone (the engine's `teamHelpEraseOwed`):
    /// the help chats held here end, and this account's help log is erased, off the main thread;
    /// then it is owed no more. "Deleting it removes it from all your devices" (docs/privacy.md).
    func eraseTeamHelpIfOwed() {
        // One at a time; a request that comes meanwhile runs once more after it.
        if teamHelpErasing {
            teamHelpEraseAgain = true
            return
        }
        teamHelpErasing = true
        Task {
            repeat {
                teamHelpEraseAgain = false
                await eraseOwedTeamHelp()
            } while teamHelpEraseAgain
            teamHelpErasing = false
        }
    }

    private func eraseOwedTeamHelp() async {
        // Not ready (signing in): the account's next ready asks again.
        guard let token = await backend.teamHelpEraseOwed(), let id = account.account?.id, let url = teamHelpLogURL(account: id) else { return }
        onTeamChatCleared?()
        await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }.value
        await backend.teamHelpErased(token)
    }
}
