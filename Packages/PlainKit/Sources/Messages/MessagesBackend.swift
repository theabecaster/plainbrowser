import Foundation
import MessagesCore

/// What the engine tells the service. Each event carries a whole value, built off the main thread.
enum MessagesBackendEvent: Sendable {
    case account(MessagesAccountState)
    case connection(MessagesConnection)
    case conversations([ConversationSummary])
    case requests([FriendRequest])
    case friends([Friend])
    /// Every account this one blocked, friends or not.
    case blocked(Set<String>)
    case bannedRule(Int?)
    /// The session's account id, nil signed out. Kept while banned, when `account` names none: a
    /// banned account may still remove its name from comments.
    case sessionAccountID(String?)
    case signInMethod(SignInMethod?)
    case profile(MessagesProfile)
    /// Every profile photo this device holds, the account's own included, by account id.
    case photos([String: ProfilePhotoFile])
    /// One photo changed; the others stay as they are.
    case photo(id: String, file: ProfilePhotoFile?)
    /// Own messages still in the outbox (Sign Out warns about them).
    case unsentCount(Int)
    /// 22 base64url characters of the account key's fingerprint (protocol §13), once keys exist.
    case codeFingerprint(String?)
    case setupStep(MessagesSetupStep)
    case sessionEnd(MessagesSessionEnd?)
    /// Rows committed for these conversations, sent before the network acknowledgement so a waiting
    /// mention tap or open gallery sees an unsend, delete or link-removing edit right away.
    /// `removedMessages`: by conversation, the message ids whose gallery items may now be gone.
    case messagesCommitted(conversationIDs: [String], removedMessages: [String: [UUID]])

    static func messagesCommitted(conversationIDs: [String]) -> Self {
        .messagesCommitted(conversationIDs: conversationIDs, removedMessages: [:])
    }
    /// Something in this conversation's messages changed: its open thread reads its window again.
    case messagesChanged(conversationID: String)
    /// How far a message's upload has come (0 to 1), nil once nothing moves.
    case transfer(conversationID: String, messageID: String, fraction: Double?)
    /// How much of one item of a message is here (0 to 1), kept while it waits for its next try by
    /// itself; nil once it is here, waits for a tap or is given up.
    case load(messageID: String, index: Int, fraction: Double?)
    /// Who is typing in a conversation now, the first to start first; empty when nobody is.
    case typing(conversationID: String, people: [Friend])
    /// Plain Team answered a question this device asked (`team_a`).
    case teamAnswer(TeamAnswer)
    /// The DM with Plain Team was deleted on another phone: this phone's help log goes too.
    case teamChatCleared
    /// The comments whose Delete is still being repeated.
    case commentsDeleting(Set<UUID>)
    /// A pending Delete was refused in the end: the comment is still there.
    case commentDeleteRefused(UUID)
    case commentDeleteConfirmed(UUID)
    /// Pending Deletes discarded by Clear History and Data: open comment sheets show those comments
    /// again.
    case commentDeletesCancelled([UUID])
    case commentNameRemoved(commentID: UUID, accountID: String)
    // Use Another Device.
    case joinAvailability(JoinAvailability)
    case joinCode(JoinCodeState)
    case pendingJoins([PendingJoin])
    /// Why setup is not moving (offline, the server unreachable); nil once it moves.
    case setupProblem(SetupProblem?)
    /// This device holds the account key a scan brought (Sign Out asks before it forgets it).
    case joinedKey(Bool)
    /// Messages for this device are gone for good, and the person was not told yet.
    case loss(Bool)
    case history(MessagesHistoryState)
    /// The quick reactions' row for the account now (`ReactionUses.quickRow`).
    case quickReactions(QuickReactions)
}

enum SendStoreOutcome: Equatable, Sendable {
    case stored
    case cancelled
    case failed
}

enum NotificationReplyOutcome: Equatable, Sendable {
    case sent
    case queued
    case keptAsDraft(conversationID: String?)
    case notKept
    case stale
}

/// The engine behind `MessagesService`: the real one (store, network, sync) or the fixtures. Every
/// method runs off the main thread.
protocol MessagesBackend: Sendable {
    /// One stream for the service's life. The current state is replayed to it at once.
    func events() -> AsyncStream<MessagesBackendEvent>
    /// Whether a remembered Sign Out intent quarantines the session: the UI keeps `.loading`, while
    /// extensions, notifications and badge treat it as signed out.
    func signOutQuarantinedStream() -> AsyncStream<Bool>
    /// The profile as last published, read at once; the event stream may deliver it later.
    nonisolated var publishedProfile: MessagesProfile { get }

    /// The app became active or inactive: the event stream is held only while active.
    func setActive(_ active: Bool) async

    // Comment mentions.
    func postComment(
        _ draft: CommentMentionDraft, post: @escaping @Sendable () async -> Result<Comment, CommentsError>
    ) async -> Result<Comment, CommentsError>
    func commentMentionCounts(accountIDs: [String], excluding commentID: UUID?) async -> [String: Int]
    /// `account`: the account that tapped; the request goes only while it is signed in. Nil: the
    /// account signed in when it reaches Messages.
    func deleteComment(_ id: UUID, host: String, tappedAt: Date, account: String?) async -> CommentDeleteOutcome
    func removeMyName(fromComment id: UUID, account: String?) async -> Result<Void, CommentsError>
    /// Your Name in Comments: a page of the comments that show the account's name.
    func namesInComments(cursor: String?, account: String?) async -> Result<CommentNamesPage, CommentsError>
    func commentMentionTarget(for tap: CommentMentionTap) async -> CommentMentionTarget?
    /// A fresh catch-up for a mention row's tap. False when the server could not be reached.
    func commentMentionCatchUp() async -> Bool
    /// False when the rows could not be removed.
    func clearCommentMentions() async -> Bool

    var apiBaseURL: URL { get }
    var clientHeader: String { get }
    /// Sends `request` with the bound session's token. Any HTTP status is returned, not thrown.
    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Sends `request` with any session's token: bound or not, banned too (the account's own
    /// Notices, docs/messages-api.md §12b). Any HTTP status is returned, not thrown.
    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// `name`: the one Apple shared, kept for a new account's profile.
    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?) async throws
    func signInForDevelopment(name: String) async throws
    func checkHandle(_ handle: String) async throws -> HandleAvailability
    func setHandle(_ handle: String) async throws
    func signOut() async throws
    func registerPushToken(_ token: Data, sandbox: Bool) async
    /// Sets Messages up again on this device with a new account key (`.keyMissing`). Throws
    /// `.reauthRequired` when the sign-in is not fresh.
    func replaceAccountKey() async throws
    /// Keep Waiting: setup runs again, waiting for the account key once more.
    func retrySetup() async
    func clearSessionEnd() async
    /// The list's line about messages that are gone was read: it never comes back for that loss.
    func lossSeen() async
    /// "Sign in again" reached another account (`.differentAccount`): erase this device's data
    /// and continue with it, or keep the device as it was.
    func confirmAccountSwitch() async throws
    func cancelAccountSwitch() async
    /// iOS woke Plain in the background: prekeys, what waits in the queue and a pending sign-out.
    func backgroundRefresh() async

    // Use Another Device.
    func refreshJoinAvailability() async
    func startJoinCode(isPad: Bool) async
    func stopJoinCode() async
    func refreshLiveJoins() async
    func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest
    func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome

    func lookUp(handle: String) async throws -> Friend
    func openConversation(withAccount accountID: String) async throws -> String
    func accept(requestID: String) async throws
    func delete(requestID: String) async throws
    func setBlocked(_ blocked: Bool, accountID: String) async throws
    /// Accept on a key change row: the person's new key becomes the pinned one (protocol §6), held
    /// messages show, waiting ones go, and the account's other devices follow. `changeID` is the
    /// change the row showed: a later one is not accepted with it. Throws when it was not stored:
    /// the row still asks.
    func acceptKeyChange(accountID: String, changeID: String) async throws

    func blockedPeople() async throws -> [Friend]
    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile?, answers: [ReportedAnswer]
    ) async throws -> Bool
    /// When someone's current reaction was sent, if it is still `reaction.emoji` and this device
    /// keeps its signed envelope (30 days); nil when a report could not send it.
    func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date?
    /// The group lines a report can send: their signed envelope is kept on this device (30 days).
    /// Ids as `MessageItem.id`.
    func reportableNoticeIDs(in conversationID: String) async -> Set<String>
    func readReceipts() async -> Bool
    func setReadReceipts(_ on: Bool) async throws
    /// `GET /v1/account/status`: the ban's rule, nil when active. Also sent as `.bannedRule`.
    func banRule() async throws -> Int?

    func emailSignInStart(email: String) async throws
    func emailSignInFinish(email: String, code: String) async throws
    func emailReauthStart() async throws
    func emailReauthFinish(code: String) async throws
    func developmentEmailCode(email: String) async throws -> String

    func passkeySignInBegin(purpose: AuthPurpose) async throws -> PasskeyChallenge
    func passkeySignInFinish(
        challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data,
        userHandle: Data?
    ) async throws
    func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge
    func passkeyRegisterFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data) async throws
    func deleteAccount() async throws
    func appleNonce(purpose: AuthPurpose) async throws -> String
    func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) async throws
    func setProfile(_ profile: MessagesProfile) async throws
    func declineProfileName() async

    func check(handle: String, k: String?, scanned: Bool) async throws -> PersonCheck
    func add(_ check: PersonCheck, n: String?) async throws -> String
    func makeCodeNonce() async -> String
    func scans() -> AsyncStream<CodeScan>
    func allowNearbyMeetCode(_ code: String) async
    func accepts() -> AsyncStream<String>
    func peerAccepted(accountID: String) async -> Bool?
    func addFromNearby(_ check: PersonCheck, meetCode: String) async throws -> String

    func previewInvite(code: String) async throws -> InvitePreview
    func invites() async throws -> InviteAllowance
    func mintInvite() async throws -> Invite

    func createGroup(name: String, memberAccountIDs: [String]) async throws -> String
    func members(conversationID: String) async -> [GroupMember]
    func changeGroup(conversationID: String, change: GroupChange) async throws
    /// True once the name is applied here; false while it is still on its way.
    @discardableResult
    func renameGroup(conversationID: String, name: String) async throws -> Bool
    /// Nil removes the photo. True once the change is applied; false while it is still on its way.
    func setGroupPhoto(conversationID: String, jpeg: Data?) async throws -> Bool

    /// The newest `limit` messages, oldest first, whether older ones exist, the highest
    /// conversation `seq` this device has processed (a report's snapshot), and the id of the oldest
    /// item in the newest page (`MessagesThread.dropEarlier` cuts there), when there is more than a
    /// page.
    func messages(conversationID: String, limit: Int) async -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64, newestPage: String?)
    /// The service makes `id`, so the bubble is on screen first. False: the message could not be
    /// stored.
    @discardableResult
    func send(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> Bool
    /// Stores a send and distinguishes cancellation during staging from a store failure.
    @discardableResult
    func sendOutcome(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> SendStoreOutcome
    /// Sends what the outbox holds now, with Plain in the background: true once no own message is
    /// left on its way, false at the end of `seconds`.
    func sendDueNow(within seconds: TimeInterval) async -> Bool
    /// The conversation a notification row names by its push ref, for a row the extension could not
    /// open. Waits for the engine at a cold launch, and reads the queue for a conversation not
    /// stored yet. Nil when this account holds no such conversation.
    func conversationID(forPushThread thread: String) async -> String?
    /// The message a push names by its chat and its place there, as it may show now.
    func pushedMessage(conversationID: String, seq: UInt64) async -> PushedMessage
    /// Keeps an inline reply that could not be stored as a message: as the conversation's draft,
    /// or, for a conversation not found yet, until a connection finds it. False: nothing kept it.
    func keepNotificationReply(_ text: String, conversationID: String?, pushThread: String) async -> Bool
    /// Handles an inline notification reply inside one live session. `.stale` when `originAccount`
    /// is missing or another account's. `answering`: what the notification was made with; once
    /// stored, the reply reads the chat up to that message and no further.
    func replyFromNotification(
        _ text: String, conversationID: String?, pushThread: String, originAccount: String?, answering: NotificationRows.Made?,
        within seconds: TimeInterval
    ) async -> NotificationReplyOutcome
    func retry(messageID: String, conversationID: String) async
    /// `mentions` are in `text`'s UTF-16 units.
    func edit(messageID: String, conversationID: String, text: String, mentions: [OutgoingMention]) async throws
    func unsend(messageID: String, conversationID: String) async throws
    /// Unsends a stored message or cancels one not committed yet. True when the backend confirmed
    /// it.
    @discardableResult
    func unsendOutcome(messageID: String, conversationID: String) async throws -> Bool
    func react(emoji: String?, messageID: String, conversationID: String) async throws
    /// Countdowns: an answer (nil takes it back), and the sender's +5 Min or Cancel Countdown,
    /// whose message says `words`.
    func answerCountdown(_ answer: CountdownAnswer?, messageID: String, conversationID: String) async throws
    func changeCountdown(messageID: String, conversationID: String, change: CountdownChange, words: String) async throws
    func countdownNudgeHandles(key: String, conversationID: String) async -> [String]
    func runningCountdown(conversationID: String) async -> RunningCountdown?
    func registerActivityToken(_ token: Data?) async
    func countdownCatchingUp() async -> Bool
    func countdownDrainsCompleted() async -> Int
    func countdownCatchUp() async
    func countdownKey(messageID: String, conversationID: String) async -> String?
    func deleteLocally(messageID: String, conversationID: String) async
    /// Removes a stored message from this device or cancels one not committed yet. True when it is
    /// durably gone.
    @discardableResult
    func deleteLocallyOutcome(messageID: String, conversationID: String) async -> Bool
    /// As `deleteLocallyOutcome`, only while `account` (the tap's) is still signed in, so a menu
    /// chosen before a switch never deletes from the next account.
    func deleteForMe(messageID: String, conversationID: String, account: String) async -> Bool
    /// Loads an attachment that waits for a tap or failed for the network.
    func loadAttachment(messageID: String, index: Int, conversationID: String) async

    func draft(conversationID: String) async -> String
    func setDraft(_ text: String, mentions: [OutgoingMention], conversationID: String) async
    func markRead(conversationID: String) async
    /// The conversation is on screen (or left it): reads follow, and the server holds its pushes.
    /// `order` counts what was said, over all conversations: an older word never undoes a newer.
    func setVisible(_ visible: Bool, conversationID: String, order: Int?) async
    /// Call on every change of the composer's text. The engine decides when a signal goes
    /// (`TypingRules`).
    func setTyping(_ typing: Bool, conversationID: String) async
    func setMuted(until: Date?, conversationID: String) async throws
    func deleteConversation(conversationID: String) async throws
    /// Pins and "marked unread" belong to the account: every device follows.
    func setPinned(_ pinned: Bool, conversationID: String) async
    /// The pinned chats in the order the person put them, on every device.
    func setPinOrder(_ conversationIDs: [String]) async
    func setMarkedUnread(_ unread: Bool, conversationID: String) async
    /// Hide Media for a chat, and a message's hidden mark (docs/decisions.md, "Hidden messages").
    /// True when this device's store took the change.
    @discardableResult func setHidesMedia(_ on: Bool, conversationID: String) async -> Bool
    @discardableResult func setHidden(_ hidden: Bool, messageID: String, conversationID: String) async -> Bool
    /// Whether the account has had this one-time moment, on any of its devices. True while signed
    /// out.
    func isTaught(_ topic: String) async -> Bool
    func markTaught(_ topic: String) async

    /// Queues a typed body for Plain Team's devices only; returns its client id.
    func sendTeamBody(_ body: Data, conversationID: String, clientID: String?) async throws -> String
    /// Where each of `clientIDs` stands (`TeamSendState`); an id it does not know is missing.
    func teamSendStates(_ clientIDs: [String]) async -> [String: TeamSendState]
    /// Plain Team's pinned account key (base64url), nil before it is known.
    func plainTeamAccountKey() async -> String?
    /// Plain Team's picture in notifications: the app icon in use, as a PNG; nil for none.
    func setPlainTeamPicture(_ png: Data?) async
    /// The cloud provider while the server lets cloud answers run, else nil.
    func teamAssist() async -> TeamAssistOffer?
    /// The erase of this phone's help log owed after a delete: its token, none, or unknown (the
    /// store cannot say now). Call `teamHelpErased` once the file is gone.
    func teamHelpEraseState() async -> TeamHelpEraseState
    /// The token of `teamHelpEraseState`, nil for none or unknown.
    func teamHelpEraseOwed() async -> String?
    func teamHelpErased(_ token: String) async
    /// Who may open the help log, when the backend removes an account's files itself; nil: the
    /// service keeps its own, always open.
    nonisolated var teamLogGate: TeamLogGate? { get }
    /// A page of a tab of the chat's gallery, newest first.
    func galleryPage(_ tab: GalleryTab, conversationID: String, after cursor: GalleryCursor?, includeHidden: Bool) async -> GalleryPage
    func galleryPinned(_ tab: GalleryTab, conversationID: String, includeHidden: Bool) async -> [GalleryItem]
    /// One item as the store has it now (its message read alone), nil when it is gone.
    func galleryItem(key: String, conversationID: String) async -> GalleryItem?
    @discardableResult func setGalleryPinned(_ pinned: Bool, key: String, conversationID: String) async -> Bool
    /// The messages that mention a package's code (its key), newest first.
    func packageMentions(key: String) async -> [PackageMention]
}

/// Defaults for a backend without countdowns (the preview): refused.
extension MessagesBackend {
    func answerCountdown(_ answer: CountdownAnswer?, messageID: String, conversationID: String) async throws { throw MessagesError.notAllowed }
    func changeCountdown(messageID: String, conversationID: String, change: CountdownChange, words: String) async throws {
        throw MessagesError.notAllowed
    }
    func countdownNudgeHandles(key: String, conversationID: String) async -> [String] { [] }
    func runningCountdown(conversationID: String) async -> RunningCountdown? { nil }
    func registerActivityToken(_ token: Data?) async {}
    func countdownCatchingUp() async -> Bool { false }
    func countdownDrainsCompleted() async -> Int { 0 }
    func countdownCatchUp() async {}
    func countdownKey(messageID: String, conversationID: String) async -> String? { nil }
    func isTaught(_ topic: String) async -> Bool { true }
    func markTaught(_ topic: String) async {}
}
extension MessagesBackend {
    func signOutQuarantinedStream() -> AsyncStream<Bool> {
        AsyncStream { $0.finish() }
    }

    @discardableResult
    func sendOutcome(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> SendStoreOutcome {
        let stored = await send(message, id: id, sentAt: sentAt, conversationID: conversationID)
        return stored ? .stored : .failed
    }

    @discardableResult
    func unsendOutcome(messageID: String, conversationID: String) async throws -> Bool {
        try await unsend(messageID: messageID, conversationID: conversationID)
        return true
    }

    @discardableResult
    func deleteLocallyOutcome(messageID: String, conversationID: String) async -> Bool {
        await deleteLocally(messageID: messageID, conversationID: conversationID)
        return true
    }

    func deleteForMe(messageID: String, conversationID: String, account: String) async -> Bool {
        await deleteLocallyOutcome(messageID: messageID, conversationID: conversationID)
    }

    // Comment mentions, for a backend without them: a post only posts, nothing is counted, a Delete
    // is the sheet's own.
    func postComment(
        _ draft: CommentMentionDraft, post: @escaping @Sendable () async -> Result<Comment, CommentsError>
    ) async -> Result<Comment, CommentsError> {
        await post()
    }

    func commentMentionCounts(accountIDs: [String], excluding commentID: UUID?) async -> [String: Int] { [:] }

    func deleteComment(_ id: UUID, host: String, tappedAt: Date, account: String?) async -> CommentDeleteOutcome { .outsideWindow }

    func removeMyName(fromComment id: UUID, account: String?) async -> Result<Void, CommentsError> { .success(()) }

    func namesInComments(cursor: String?, account: String?) async -> Result<CommentNamesPage, CommentsError> { .success(CommentNamesPage(rows: [], count: 0)) }

    func commentMentionTarget(for tap: CommentMentionTap) async -> CommentMentionTarget? { nil }

    func commentMentionCatchUp() async -> Bool { true }

    func clearCommentMentions() async -> Bool { true }
}

extension MessagesBackend {
    func sendTeamBody(_ body: Data, conversationID: String, clientID: String?) async throws -> String { throw MessagesError.notAllowed }
    func teamSendStates(_ clientIDs: [String]) async -> [String: TeamSendState] { [:] }
    func plainTeamAccountKey() async -> String? { nil }
    func setPlainTeamPicture(_ png: Data?) async {}
    func teamAssist() async -> TeamAssistOffer? { nil }
    func teamHelpEraseState() async -> TeamHelpEraseState { .none }
    func teamHelpEraseOwed() async -> String? { nil }
    func teamHelpErased(_ token: String) async {}
    nonisolated var teamLogGate: TeamLogGate? { nil }
}
