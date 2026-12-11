import Foundation

/// The engine as the app reaches it (`MessagesService.live`), one engine per signed-in session
/// (docs/decisions.md, "Messages engine: one owner for every task; Sign Out: one engine per
/// session"). Every request a caller makes runs as one of the current engine's tasks
/// (`MessagesEngine.call`), so a close cancels it and waits for it. The streams are the phone's
/// (`PhoneShared`): they hear the current engine only.
///
/// Sign Out, Delete Account and the confirmed switch to another account leave the session: the
/// engine that held it shuts its fence at the tap (`MessagesEngine.leave`), and a fresh engine
/// takes its place in the same step the listeners switch to it, so nothing of the old account
/// is shown or sendable from that instant, and a new sign-in starts at once in a new store
/// folder. The old engine finishes behind the screen (`finishLeaving`): a Sign Out's flush, a
/// bounded wait for its own tasks, then its store closed and its folder removed when its last
/// task ended. Whatever a task it let go still does reaches that engine and that folder only.
/// Account changes run one at a time.
///
/// Made from `MessagesBackend` one requirement at a time: a requirement added there fails to
/// build here until it is forwarded the same way.
final class OwnedMessagesEngine: MessagesBackend, @unchecked Sendable {
    private let config: MessagesEngineConfiguration
    let phone: PhoneShared
    private let lock = NSLock()
    private var engine: MessagesEngine
    /// Left sessions' engines, from their leave until their store was let go (`released`), and
    /// their leaving's task.
    private var leavings: [ObjectIdentifier: (engine: MessagesEngine, task: Task<Void, Never>)] = [:]
    /// Leavings that ended before they were recorded (`leavingStarted`).
    private var leavingsEnded: Set<ObjectIdentifier> = []
    /// An account change runs (`beginChange`), and the ones waiting for it.
    private var changing = false
    private var changeWaiters: [Waiter] = []

    init(_ config: MessagesEngineConfiguration) {
        self.config = config
        let phone = PhoneShared(), link = HostLink()
        self.phone = phone
        engine = MessagesEngine(config, phone: phone, host: link)
        phone.listenTo(engine)
        link.owner = self
    }

    /// The engine of the session held now.
    var current: MessagesEngine { lock.withLock { engine } }

    var apiBaseURL: URL { current.apiBaseURL }
    var clientHeader: String { current.clientHeader }

    func events() -> AsyncStream<MessagesBackendEvent> {
        AsyncStream { continuation in
            let key = phone.events.add(continuation)
            continuation.onTermination = { [phone] _ in phone.events.remove(key) }
            // The state as it is now, from the current engine (a switch greets every listener).
            current.greet(key)
        }
    }

    func scans() -> AsyncStream<CodeScan> {
        AsyncStream { continuation in
            let key = phone.scans.add(continuation)
            continuation.onTermination = { [phone] _ in phone.scans.remove(key) }
        }
    }

    func accepts() -> AsyncStream<String> {
        AsyncStream { continuation in
            let key = phone.accepts.add(continuation)
            continuation.onTermination = { [phone] _ in phone.accepts.remove(key) }
        }
    }

    // MARK: Leaving a session

    func signOut() async {
        await beginChange()
        defer { endChange() }
        let old = current
        if let leaving = await old.leave(.signOut) { replace(old, leaving) }
    }

    /// Delete Account: the request runs on the current engine as one of its tasks; its yes
    /// leaves exactly the session it deleted (one signed in since is never touched).
    func deleteAccount() async throws {
        await beginChange()
        defer { endChange() }
        let engine = current
        let mark = await engine.sessionMark()
        try await engine.callThrowing { try await $0.deleteAccountRequest() }
        if let leaving = await engine.leave(.deleteAccount(mark)) { replace(engine, leaving) }
    }

    /// "Sign in again" reached another account and the person chose it: the old session is left
    /// (its data erased), and the new one is adopted by the fresh engine.
    func confirmAccountSwitch() async throws {
        await beginChange()
        defer { endChange() }
        let engine = current
        guard let pending = await engine.pendingSwitch else { throw MessagesError.notSignedIn }
        if let leaving = await engine.leave(.switchAccount) { replace(engine, leaving) }
        try await current.callThrowing { try await $0.adoptSwitch(pending.signedIn, method: pending.method) }
    }

    /// The step that puts a fresh engine in place of `old`, which left its session (`leave`,
    /// from here or from inside the engine: an account deleted elsewhere). Nothing waits: the
    /// listeners hear the fresh engine from this step on and are greeted by it (signed out),
    /// and the rest of the leaving runs behind the screen. A second call for the same engine,
    /// or for one no longer current, does nothing.
    func replace(_ old: MessagesEngine, _ leaving: MessagesEngine.Leaving) {
        let (next, over) = lock.withLock { () -> (MessagesEngine?, [PhoneShared.Detached]) in
            guard engine === old else { return (nil, []) }
            // First, so the fresh engine's start does not sweep the folder away.
            let over = phone.detach(
                .init(engine: ObjectIdentifier(old), folder: leaving.folder, store: leaving.store),
                flushing: leaving.reason == .signOut && leaving.kept ? leaving.pending : nil
            )
            let link = HostLink()
            let next = MessagesEngine(config, phone: phone, host: link, notice: leaving.notice)
            link.owner = self
            engine = next
            phone.listenTo(next)
            return (next, over)
        }
        guard let next else { return }
        // Over `messagesDetachedStoresMax`: the oldest left session's folder goes now and its
        // store is closed under its late task (whose writes then fail).
        for left in over {
            MessagesEngine.removeStoreFiles(in: left.folder)
            phone.released(left.engine)
            if let store = left.store { DispatchQueue.global(qos: .utility).async { store.close() } }
        }
        next.greet(nil)
        startLeaving(old, leaving)
    }

    func leavingStarted(_ key: ObjectIdentifier, _ old: MessagesEngine, _ task: Task<Void, Never>) {
        lock.withLock {
            if leavingsEnded.remove(key) == nil { leavings[key] = (old, task) }
        }
    }

    func leavingEnded(_ key: ObjectIdentifier) {
        lock.withLock {
            if leavings.removeValue(forKey: key) == nil { leavingsEnded.insert(key) }
        }
    }

    /// Account changes run one at a time, each to its end, so none leaves what another signed in.
    private func beginChange() async {
        while true {
            let waiter: Waiter? = lock.withLock {
                guard changing else {
                    changing = true
                    return nil
                }
                let waiter = Waiter()
                changeWaiters.append(waiter)
                return waiter
            }
            guard let waiter else { return }
            await waiter.wait(cancellable: false)
        }
    }

    private func endChange() {
        let waiting = lock.withLock { () -> [Waiter] in
            changing = false
            defer { changeWaiters = [] }
            return changeWaiters
        }
        for w in waiting { w.resume() }
    }

    // MARK: Closing (tests)

    /// Plain closed: the current engine closed (`MessagesEngine.close`), and every left
    /// session's leaving waited for, to its release: its tasks, let go or not, ended, its store
    /// closed and its folder removed. A test calls it before it removes a folder.
    func close() async {
        await current.close()
        await leavingsDone()
    }

    /// Every left session's leaving ended and its engine released its store (tests).
    func leavingsDone() async {
        while let leaving = lock.withLock({ leavings.values.first }) {
            await leaving.task.value
        }
    }

    /// Left sessions still finishing (tests).
    var leavingCount: Int { lock.withLock { leavings.count } }

    func setActive(_ active: Bool) async {
        await current.call(()) { await $0.setActive(active) }
    }

    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await current.callThrowing { try await $0.authorizedData(for: request) }
    }

    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?) async throws {
        try await current.callThrowing { try await $0.signInWithApple(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name) }
    }

    func signInForDevelopment(name: String) async throws {
        try await current.callThrowing { try await $0.signInForDevelopment(name: name) }
    }

    func checkHandle(_ handle: String) async throws -> HandleAvailability {
        try await current.callThrowing { try await $0.checkHandle(handle) }
    }

    func setHandle(_ handle: String) async throws {
        try await current.callThrowing { try await $0.setHandle(handle) }
    }

    func registerPushToken(_ token: Data, sandbox: Bool) async {
        await current.call(()) { await $0.registerPushToken(token, sandbox: sandbox) }
    }

    func replaceAccountKey() async throws {
        try await current.callThrowing { try await $0.replaceAccountKey() }
    }

    func retrySetup() async {
        await current.call(()) { await $0.retrySetup() }
    }

    func clearSessionEnd() async {
        await current.call(()) { await $0.clearSessionEnd() }
    }

    func cancelAccountSwitch() async {
        await current.call(()) { await $0.cancelAccountSwitch() }
    }

    func backgroundRefresh() async {
        await current.call(()) { await $0.backgroundRefresh() }
    }

    func lookUp(handle: String) async throws -> Friend {
        try await current.callThrowing { try await $0.lookUp(handle: handle) }
    }

    func openConversation(withAccount accountID: String) async throws -> String {
        try await current.callThrowing { try await $0.openConversation(withAccount: accountID) }
    }

    func accept(requestID: String) async throws {
        try await current.callThrowing { try await $0.accept(requestID: requestID) }
    }

    func delete(requestID: String) async throws {
        try await current.callThrowing { try await $0.delete(requestID: requestID) }
    }

    func setBlocked(_ blocked: Bool, accountID: String) async throws {
        try await current.callThrowing { try await $0.setBlocked(blocked, accountID: accountID) }
    }

    func acceptKeyChange(accountID: String, devicesOnly: Bool) async {
        await current.call(()) { await $0.acceptKeyChange(accountID: accountID, devicesOnly: devicesOnly) }
    }

    func blockedPeople() async throws -> [Friend] {
        try await current.callThrowing { try await $0.blockedPeople() }
    }

    func report(conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String], contextMessageIDs: [String], seenThroughSeq: Int64?) async throws -> Bool {
        try await current.callThrowing { try await $0.report(conversationID: conversationID, category: category, note: note, reportedAccountIDs: reportedAccountIDs, chosenMessageIDs: chosenMessageIDs, contextMessageIDs: contextMessageIDs, seenThroughSeq: seenThroughSeq) }
    }

    func readReceipts() async -> Bool {
        await current.call(false) { await $0.readReceipts() }
    }

    func setReadReceipts(_ on: Bool) async throws {
        try await current.callThrowing { try await $0.setReadReceipts(on) }
    }

    func banRule() async throws -> Int? {
        try await current.callThrowing { try await $0.banRule() }
    }

    func emailSignInStart(email: String) async throws {
        try await current.callThrowing { try await $0.emailSignInStart(email: email) }
    }

    func emailSignInFinish(email: String, code: String) async throws {
        try await current.callThrowing { try await $0.emailSignInFinish(email: email, code: code) }
    }

    func emailReauthStart() async throws {
        try await current.callThrowing { try await $0.emailReauthStart() }
    }

    func emailReauthFinish(code: String) async throws {
        try await current.callThrowing { try await $0.emailReauthFinish(code: code) }
    }

    func developmentEmailCode(email: String) async throws -> String {
        try await current.callThrowing { try await $0.developmentEmailCode(email: email) }
    }

    func passkeySignInBegin(purpose: AuthPurpose) async throws -> PasskeyChallenge {
        try await current.callThrowing { try await $0.passkeySignInBegin(purpose: purpose) }
    }

    func passkeySignInFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data, userHandle: Data?) async throws {
        try await current.callThrowing { try await $0.passkeySignInFinish(challengeID: challengeID, credentialID: credentialID, clientDataJSON: clientDataJSON, authenticatorData: authenticatorData, signature: signature, userHandle: userHandle) }
    }

    func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        try await current.callThrowing { try await $0.passkeyRegisterBegin(inviteCode: inviteCode) }
    }

    func passkeyRegisterFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data) async throws {
        try await current.callThrowing { try await $0.passkeyRegisterFinish(challengeID: challengeID, credentialID: credentialID, clientDataJSON: clientDataJSON, attestationObject: attestationObject) }
    }

    func appleNonce(purpose: AuthPurpose) async throws -> String {
        try await current.callThrowing { try await $0.appleNonce(purpose: purpose) }
    }

    func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) async throws {
        try await current.callThrowing { try await $0.reauthenticateWithApple(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce) }
    }

    func setProfile(_ profile: MessagesProfile) async throws {
        try await current.callThrowing { try await $0.setProfile(profile) }
    }

    func declineProfileName() async {
        await current.call(()) { await $0.declineProfileName() }
    }

    func check(handle: String, k: String?, scanned: Bool) async throws -> PersonCheck {
        try await current.callThrowing { try await $0.check(handle: handle, k: k, scanned: scanned) }
    }

    func add(_ check: PersonCheck, n: String?) async throws -> String {
        try await current.callThrowing { try await $0.add(check, n: n) }
    }

    func makeCodeNonce() async -> String {
        await current.call("") { await $0.makeCodeNonce() }
    }

    func allowNearbyMeetCode(_ code: String) async {
        await current.call(()) { await $0.allowNearbyMeetCode(code) }
    }

    func peerAccepted(accountID: String) async -> Bool? {
        await current.call(nil) { await $0.peerAccepted(accountID: accountID) }
    }

    func addFromNearby(_ check: PersonCheck, meetCode: String) async throws -> String {
        try await current.callThrowing { try await $0.addFromNearby(check, meetCode: meetCode) }
    }

    func previewInvite(code: String) async throws -> InvitePreview {
        try await current.callThrowing { try await $0.previewInvite(code: code) }
    }

    func invites() async throws -> InviteAllowance {
        try await current.callThrowing { try await $0.invites() }
    }

    func mintInvite() async throws -> Invite {
        try await current.callThrowing { try await $0.mintInvite() }
    }

    func createGroup(name: String, memberAccountIDs: [String]) async throws -> String {
        try await current.callThrowing { try await $0.createGroup(name: name, memberAccountIDs: memberAccountIDs) }
    }

    func members(conversationID: String) async -> [GroupMember] {
        await current.call([]) { await $0.members(conversationID: conversationID) }
    }

    func changeGroup(conversationID: String, change: GroupChange) async throws {
        try await current.callThrowing { try await $0.changeGroup(conversationID: conversationID, change: change) }
    }

    @discardableResult func renameGroup(conversationID: String, name: String) async throws -> Bool {
        try await current.callThrowing { try await $0.renameGroup(conversationID: conversationID, name: name) }
    }

    func setGroupPhoto(conversationID: String, jpeg: Data?) async throws -> Bool {
        try await current.callThrowing { try await $0.setGroupPhoto(conversationID: conversationID, jpeg: jpeg) }
    }

    func messages(conversationID: String, limit: Int) async -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64) {
        await current.call((items: [], hasEarlier: false, latestSeq: 0)) { await $0.messages(conversationID: conversationID, limit: limit) }
    }

    @discardableResult func send(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> Bool {
        await current.call(false) { await $0.send(message, id: id, sentAt: sentAt, conversationID: conversationID) }
    }

    func sendDueNow(within seconds: TimeInterval) async -> Bool {
        await current.call(false) { await $0.sendDueNow(within: seconds) }
    }

    func conversationID(forPushThread thread: String) async -> String? {
        await current.call(nil) { await $0.conversationID(forPushThread: thread) }
    }

    func keepNotificationReply(_ text: String, conversationID: String?, pushThread: String) async -> Bool {
        await current.call(false) { await $0.keepNotificationReply(text, conversationID: conversationID, pushThread: pushThread) }
    }

    func retry(messageID: String, conversationID: String) async {
        await current.call(()) { await $0.retry(messageID: messageID, conversationID: conversationID) }
    }

    func edit(messageID: String, conversationID: String, text: String, mentions: [OutgoingMention]) async throws {
        try await current.callThrowing { try await $0.edit(messageID: messageID, conversationID: conversationID, text: text, mentions: mentions) }
    }

    func unsend(messageID: String, conversationID: String) async throws {
        try await current.callThrowing { try await $0.unsend(messageID: messageID, conversationID: conversationID) }
    }

    func react(emoji: String?, messageID: String, conversationID: String) async throws {
        try await current.callThrowing { try await $0.react(emoji: emoji, messageID: messageID, conversationID: conversationID) }
    }

    func deleteLocally(messageID: String, conversationID: String) async {
        await current.call(()) { await $0.deleteLocally(messageID: messageID, conversationID: conversationID) }
    }

    func loadAttachment(messageID: String, index: Int, conversationID: String) async {
        await current.call(()) { await $0.loadAttachment(messageID: messageID, index: index, conversationID: conversationID) }
    }

    func draft(conversationID: String) async -> String {
        await current.call("") { await $0.draft(conversationID: conversationID) }
    }

    func setDraft(_ text: String, mentions: [OutgoingMention], conversationID: String) async {
        await current.call(()) { await $0.setDraft(text, mentions: mentions, conversationID: conversationID) }
    }

    func markRead(conversationID: String) async {
        await current.call(()) { await $0.markRead(conversationID: conversationID) }
    }

    func setVisible(_ visible: Bool, conversationID: String) async {
        await current.call(()) { await $0.setVisible(visible, conversationID: conversationID) }
    }

    func setTyping(_ typing: Bool, conversationID: String) async {
        await current.call(()) { await $0.setTyping(typing, conversationID: conversationID) }
    }

    func setMuted(until: Date?, conversationID: String) async throws {
        try await current.callThrowing { try await $0.setMuted(until: until, conversationID: conversationID) }
    }

    func deleteConversation(conversationID: String) async throws {
        try await current.callThrowing { try await $0.deleteConversation(conversationID: conversationID) }
    }

    func setPinned(_ pinned: Bool, conversationID: String) async {
        await current.call(()) { await $0.setPinned(pinned, conversationID: conversationID) }
    }

    func setMarkedUnread(_ unread: Bool, conversationID: String) async {
        await current.call(()) { await $0.setMarkedUnread(unread, conversationID: conversationID) }
    }

    @discardableResult func setHidesMedia(_ on: Bool, conversationID: String) async -> Bool {
        await current.call(false) { await $0.setHidesMedia(on, conversationID: conversationID) }
    }

    @discardableResult func setHidden(_ hidden: Bool, messageID: String, conversationID: String) async -> Bool {
        await current.call(false) { await $0.setHidden(hidden, messageID: messageID, conversationID: conversationID) }
    }
}

/// The Share extension's records go into the current engine's outbox under their own ids
/// (`MessagesService.importHandoff` looks for this conformance; without it a record would be
/// sent again under a new id through the composer).
extension OwnedMessagesEngine: HandoffOutbox {
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date, sealed: Data?, sent: HandoffRecord.Sent?
    ) async -> Bool {
        await current.call(false) {
            await $0.enqueueHandoff(clientID: clientID, message: message, conversationID: conversationID, createdAt: createdAt, sealed: sealed, sent: sent)
        }
    }

    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date, sealed: Data?, sent: HandoffRecord.Sent?,
        picture: HandoffRecord.Picture?
    ) async -> Bool {
        await current.call(false) {
            await $0.enqueueHandoff(
                clientID: clientID, message: message, conversationID: conversationID, createdAt: createdAt, sealed: sealed, sent: sent, picture: picture
            )
        }
    }
}
