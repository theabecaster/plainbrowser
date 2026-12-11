import Foundation

/// The engine as the app reaches it (`MessagesService.live`): every request a caller makes runs
/// as one of the engine's tasks (`MessagesEngine.call`), so a close or a Sign Out cancels it and
/// waits for it, and refuses it once closed. From the tap of Sign Out on, a request waits until
/// the erase is done and then runs on no account: nothing of the old account is sent or shown. Three requests close the engine themselves and
/// run as they are: Sign Out, Delete Account and the confirmed switch to another account (each
/// erases through `eraseLocal`, which waits for every task). The streams only add a listener.
///
/// Made from `MessagesBackend` one requirement at a time: a requirement added there fails to
/// build here until it is forwarded the same way.
struct OwnedMessagesEngine: MessagesBackend {
    let engine: MessagesEngine

    var apiBaseURL: URL { engine.apiBaseURL }
    var clientHeader: String { engine.clientHeader }

    func events() -> AsyncStream<MessagesBackendEvent> {
        engine.events()
    }

    func setActive(_ active: Bool) async {
        await engine.call(()) { await $0.setActive(active) }
    }

    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await engine.callThrowing { try await $0.authorizedData(for: request) }
    }

    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?) async throws {
        try await engine.callThrowing { try await $0.signInWithApple(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name) }
    }

    func signInForDevelopment(name: String) async throws {
        try await engine.callThrowing { try await $0.signInForDevelopment(name: name) }
    }

    func checkHandle(_ handle: String) async throws -> HandleAvailability {
        try await engine.callThrowing { try await $0.checkHandle(handle) }
    }

    func setHandle(_ handle: String) async throws {
        try await engine.callThrowing { try await $0.setHandle(handle) }
    }

    func signOut() async {
        await engine.signOut()
    }

    func registerPushToken(_ token: Data, sandbox: Bool) async {
        await engine.call(()) { await $0.registerPushToken(token, sandbox: sandbox) }
    }

    func replaceAccountKey() async throws {
        try await engine.callThrowing { try await $0.replaceAccountKey() }
    }

    func retrySetup() async {
        await engine.call(()) { await $0.retrySetup() }
    }

    func clearSessionEnd() async {
        await engine.call(()) { await $0.clearSessionEnd() }
    }

    func confirmAccountSwitch() async throws {
        try await engine.confirmAccountSwitch()
    }

    func cancelAccountSwitch() async {
        await engine.call(()) { await $0.cancelAccountSwitch() }
    }

    func backgroundRefresh() async {
        await engine.call(()) { await $0.backgroundRefresh() }
    }

    func lookUp(handle: String) async throws -> Friend {
        try await engine.callThrowing { try await $0.lookUp(handle: handle) }
    }

    func openConversation(withAccount accountID: String) async throws -> String {
        try await engine.callThrowing { try await $0.openConversation(withAccount: accountID) }
    }

    func accept(requestID: String) async throws {
        try await engine.callThrowing { try await $0.accept(requestID: requestID) }
    }

    func delete(requestID: String) async throws {
        try await engine.callThrowing { try await $0.delete(requestID: requestID) }
    }

    func setBlocked(_ blocked: Bool, accountID: String) async throws {
        try await engine.callThrowing { try await $0.setBlocked(blocked, accountID: accountID) }
    }

    func acceptKeyChange(accountID: String, devicesOnly: Bool) async {
        await engine.call(()) { await $0.acceptKeyChange(accountID: accountID, devicesOnly: devicesOnly) }
    }

    func blockedPeople() async throws -> [Friend] {
        try await engine.callThrowing { try await $0.blockedPeople() }
    }

    func report(conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String], contextMessageIDs: [String], seenThroughSeq: Int64?) async throws -> Bool {
        try await engine.callThrowing { try await $0.report(conversationID: conversationID, category: category, note: note, reportedAccountIDs: reportedAccountIDs, chosenMessageIDs: chosenMessageIDs, contextMessageIDs: contextMessageIDs, seenThroughSeq: seenThroughSeq) }
    }

    func readReceipts() async -> Bool {
        await engine.call(false) { await $0.readReceipts() }
    }

    func setReadReceipts(_ on: Bool) async throws {
        try await engine.callThrowing { try await $0.setReadReceipts(on) }
    }

    func banRule() async throws -> Int? {
        try await engine.callThrowing { try await $0.banRule() }
    }

    func emailSignInStart(email: String) async throws {
        try await engine.callThrowing { try await $0.emailSignInStart(email: email) }
    }

    func emailSignInFinish(email: String, code: String) async throws {
        try await engine.callThrowing { try await $0.emailSignInFinish(email: email, code: code) }
    }

    func emailReauthStart() async throws {
        try await engine.callThrowing { try await $0.emailReauthStart() }
    }

    func emailReauthFinish(code: String) async throws {
        try await engine.callThrowing { try await $0.emailReauthFinish(code: code) }
    }

    func developmentEmailCode(email: String) async throws -> String {
        try await engine.callThrowing { try await $0.developmentEmailCode(email: email) }
    }

    func passkeySignInBegin(purpose: AuthPurpose) async throws -> PasskeyChallenge {
        try await engine.callThrowing { try await $0.passkeySignInBegin(purpose: purpose) }
    }

    func passkeySignInFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data, userHandle: Data?) async throws {
        try await engine.callThrowing { try await $0.passkeySignInFinish(challengeID: challengeID, credentialID: credentialID, clientDataJSON: clientDataJSON, authenticatorData: authenticatorData, signature: signature, userHandle: userHandle) }
    }

    func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        try await engine.callThrowing { try await $0.passkeyRegisterBegin(inviteCode: inviteCode) }
    }

    func passkeyRegisterFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data) async throws {
        try await engine.callThrowing { try await $0.passkeyRegisterFinish(challengeID: challengeID, credentialID: credentialID, clientDataJSON: clientDataJSON, attestationObject: attestationObject) }
    }

    func deleteAccount() async throws {
        try await engine.deleteAccount()
    }

    func appleNonce(purpose: AuthPurpose) async throws -> String {
        try await engine.callThrowing { try await $0.appleNonce(purpose: purpose) }
    }

    func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) async throws {
        try await engine.callThrowing { try await $0.reauthenticateWithApple(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce) }
    }

    func setProfile(_ profile: MessagesProfile) async throws {
        try await engine.callThrowing { try await $0.setProfile(profile) }
    }

    func declineProfileName() async {
        await engine.call(()) { await $0.declineProfileName() }
    }

    func check(handle: String, k: String?, scanned: Bool) async throws -> PersonCheck {
        try await engine.callThrowing { try await $0.check(handle: handle, k: k, scanned: scanned) }
    }

    func add(_ check: PersonCheck, n: String?) async throws -> String {
        try await engine.callThrowing { try await $0.add(check, n: n) }
    }

    func makeCodeNonce() async -> String {
        await engine.call("") { await $0.makeCodeNonce() }
    }

    func scans() -> AsyncStream<CodeScan> {
        engine.scans()
    }

    func allowNearbyMeetCode(_ code: String) async {
        await engine.call(()) { await $0.allowNearbyMeetCode(code) }
    }

    func accepts() -> AsyncStream<String> {
        engine.accepts()
    }

    func peerAccepted(accountID: String) async -> Bool? {
        await engine.call(nil) { await $0.peerAccepted(accountID: accountID) }
    }

    func addFromNearby(_ check: PersonCheck, meetCode: String) async throws -> String {
        try await engine.callThrowing { try await $0.addFromNearby(check, meetCode: meetCode) }
    }

    func previewInvite(code: String) async throws -> InvitePreview {
        try await engine.callThrowing { try await $0.previewInvite(code: code) }
    }

    func invites() async throws -> InviteAllowance {
        try await engine.callThrowing { try await $0.invites() }
    }

    func mintInvite() async throws -> Invite {
        try await engine.callThrowing { try await $0.mintInvite() }
    }

    func createGroup(name: String, memberAccountIDs: [String]) async throws -> String {
        try await engine.callThrowing { try await $0.createGroup(name: name, memberAccountIDs: memberAccountIDs) }
    }

    func members(conversationID: String) async -> [GroupMember] {
        await engine.call([]) { await $0.members(conversationID: conversationID) }
    }

    func changeGroup(conversationID: String, change: GroupChange) async throws {
        try await engine.callThrowing { try await $0.changeGroup(conversationID: conversationID, change: change) }
    }

    @discardableResult func renameGroup(conversationID: String, name: String) async throws -> Bool {
        try await engine.callThrowing { try await $0.renameGroup(conversationID: conversationID, name: name) }
    }

    func setGroupPhoto(conversationID: String, jpeg: Data?) async throws -> Bool {
        try await engine.callThrowing { try await $0.setGroupPhoto(conversationID: conversationID, jpeg: jpeg) }
    }

    func messages(conversationID: String, limit: Int) async -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64) {
        await engine.call((items: [], hasEarlier: false, latestSeq: 0)) { await $0.messages(conversationID: conversationID, limit: limit) }
    }

    @discardableResult func send(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> Bool {
        await engine.call(false) { await $0.send(message, id: id, sentAt: sentAt, conversationID: conversationID) }
    }

    func sendDueNow(within seconds: TimeInterval) async -> Bool {
        await engine.call(false) { await $0.sendDueNow(within: seconds) }
    }

    func conversationID(forPushThread thread: String) async -> String? {
        await engine.call(nil) { await $0.conversationID(forPushThread: thread) }
    }

    func keepNotificationReply(_ text: String, conversationID: String?, pushThread: String) async -> Bool {
        await engine.call(false) { await $0.keepNotificationReply(text, conversationID: conversationID, pushThread: pushThread) }
    }

    func retry(messageID: String, conversationID: String) async {
        await engine.call(()) { await $0.retry(messageID: messageID, conversationID: conversationID) }
    }

    func edit(messageID: String, conversationID: String, text: String, mentions: [OutgoingMention]) async throws {
        try await engine.callThrowing { try await $0.edit(messageID: messageID, conversationID: conversationID, text: text, mentions: mentions) }
    }

    func unsend(messageID: String, conversationID: String) async throws {
        try await engine.callThrowing { try await $0.unsend(messageID: messageID, conversationID: conversationID) }
    }

    func react(emoji: String?, messageID: String, conversationID: String) async throws {
        try await engine.callThrowing { try await $0.react(emoji: emoji, messageID: messageID, conversationID: conversationID) }
    }

    func deleteLocally(messageID: String, conversationID: String) async {
        await engine.call(()) { await $0.deleteLocally(messageID: messageID, conversationID: conversationID) }
    }

    func loadAttachment(messageID: String, index: Int, conversationID: String) async {
        await engine.call(()) { await $0.loadAttachment(messageID: messageID, index: index, conversationID: conversationID) }
    }

    func draft(conversationID: String) async -> String {
        await engine.call("") { await $0.draft(conversationID: conversationID) }
    }

    func setDraft(_ text: String, mentions: [OutgoingMention], conversationID: String) async {
        await engine.call(()) { await $0.setDraft(text, mentions: mentions, conversationID: conversationID) }
    }

    func markRead(conversationID: String) async {
        await engine.call(()) { await $0.markRead(conversationID: conversationID) }
    }

    func setVisible(_ visible: Bool, conversationID: String) async {
        await engine.call(()) { await $0.setVisible(visible, conversationID: conversationID) }
    }

    func setTyping(_ typing: Bool, conversationID: String) async {
        await engine.call(()) { await $0.setTyping(typing, conversationID: conversationID) }
    }

    func setMuted(until: Date?, conversationID: String) async throws {
        try await engine.callThrowing { try await $0.setMuted(until: until, conversationID: conversationID) }
    }

    func deleteConversation(conversationID: String) async throws {
        try await engine.callThrowing { try await $0.deleteConversation(conversationID: conversationID) }
    }

    func setPinned(_ pinned: Bool, conversationID: String) async {
        await engine.call(()) { await $0.setPinned(pinned, conversationID: conversationID) }
    }

    func setMarkedUnread(_ unread: Bool, conversationID: String) async {
        await engine.call(()) { await $0.setMarkedUnread(unread, conversationID: conversationID) }
    }

    @discardableResult func setHidesMedia(_ on: Bool, conversationID: String) async -> Bool {
        await engine.call(false) { await $0.setHidesMedia(on, conversationID: conversationID) }
    }

    @discardableResult func setHidden(_ hidden: Bool, messageID: String, conversationID: String) async -> Bool {
        await engine.call(false) { await $0.setHidden(hidden, messageID: messageID, conversationID: conversationID) }
    }

}
