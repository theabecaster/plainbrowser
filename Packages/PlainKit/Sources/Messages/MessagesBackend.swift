import Foundation

/// What the engine tells the service. Each event carries a whole value, built off the main thread.
enum MessagesBackendEvent: Sendable {
    case account(MessagesAccountState)
    case connection(MessagesConnection)
    case conversations([ConversationSummary])
    case requests([FriendRequest])
    case friends([Friend])
    /// Every account this one blocked, friends or not.
    case blocked(Set<String>)
    /// The rule a ban names (moderation §7.4), when the account is banned and the server said.
    case bannedRule(Int?)
    /// Something in this conversation's messages changed: its open thread reads its window again.
    case messagesChanged(conversationID: String)
}

/// The engine behind `MessagesService`: the real one (store, network, sync) or the fixtures.
/// Every method runs off the main thread.
protocol MessagesBackend: Sendable {
    /// One stream for the service's life. The current state is replayed to it at once.
    func events() -> AsyncStream<MessagesBackendEvent>

    /// The app became active or inactive: the event stream is held only while active.
    func setActive(_ active: Bool) async

    /// The API host of this build's environment, and the `Plain-Client` header value.
    var apiBaseURL: URL { get }
    var clientHeader: String { get }
    /// Sends `request` with the bound session's token. Any HTTP status is returned, not thrown.
    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    // Account.
    func appleNonce() async throws -> String
    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?) async throws
    func signInForDevelopment(name: String) async throws
    func checkHandle(_ handle: String) async throws -> HandleAvailability
    func setHandle(_ handle: String) async throws
    func signOut() async
    func registerPushToken(_ token: Data, sandbox: Bool) async

    // People.
    func lookUp(handle: String) async throws -> Friend
    func openConversation(withAccount accountID: String) async throws -> String
    func accept(requestID: String) async throws
    func delete(requestID: String) async throws
    func setBlocked(_ blocked: Bool, accountID: String) async throws

    func blockedPeople() async throws -> [Friend]
    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String]
    ) async throws -> Bool
    func readReceipts() async -> Bool
    func setReadReceipts(_ on: Bool) async throws
    /// `GET /v1/account/status`: the ban's rule, nil when active. Also sent as `.bannedRule`.
    func banRule() async throws -> Int?

    // Messages.
    /// The newest `limit` messages, oldest first, and whether older ones exist.
    func messages(conversationID: String, limit: Int) async -> (items: [MessageItem], hasEarlier: Bool)
    /// `id` was made by the service, so the bubble is on screen before this returns.
    func send(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async
    func retry(messageID: String, conversationID: String) async
    func edit(messageID: String, conversationID: String, text: String) async throws
    func unsend(messageID: String, conversationID: String) async throws
    func react(emoji: String?, messageID: String, conversationID: String) async throws
    func deleteLocally(messageID: String, conversationID: String) async

    // Conversation state.
    func draft(conversationID: String) async -> String
    func setDraft(_ text: String, conversationID: String) async
    func markRead(conversationID: String) async
    /// The conversation is on screen (or left it): reads follow, and the server holds its pushes.
    func setVisible(_ visible: Bool, conversationID: String) async
    func setMuted(until: Date?, conversationID: String) async throws
    func deleteConversation(conversationID: String) async throws
}
