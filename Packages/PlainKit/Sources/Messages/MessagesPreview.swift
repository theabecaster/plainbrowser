import BrowserCore
import Foundation
import MessagesCore
import Synchronization

extension MessagesService {
    /// A working in-memory Messages with fixed people and conversations, for UI work and UI tests
    /// (`-PlainMessagesFixtures`). No network, no Keychain, no disk. Sends, edits, unsends,
    /// reactions, drafts, requests and blocks all behave; nothing answers back.
    ///
    /// `signedIn: false` starts at the signed-out screen; `signInForDevelopment` then signs in.
    public static func preview(signedIn: Bool = true) -> MessagesService {
        let service = MessagesService(backend: PreviewBackend(signedIn: signedIn))
        #if DEBUG
        service.startPlainTeamPreviewIfAsked()
        #endif
        return service
    }

    #if DEBUG
    /// `-PlainTeamPreview <what>` beside `-PlainMessagesFixtures` (UI tests, captures): Messages
    /// with Plain Team's chat alone, on the real model. `fresh`: after Start Fresh, the chat made a
    /// minute ago and no message in it. `new`: a new account, its chat made now, its hello after 12 s.
    /// Nothing answers: a question gets the AI card, and Not Now the phone's own answer.
    private func startPlainTeamPreviewIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainTeamPreview"), index + 1 < arguments.count else { return }
        let isNew = arguments[index + 1] == "new"
        let account = "04690d1f-e400-47e4-a59d-0fbe29efcd14", id = "0193f5a2-7c1e-7000-8000-00000000c0de"
        plainTeamAnchor = FixedChoices.PlainTeamAnchor(accountID: account, accountKey: "preview")
        teamHelpDirectory = FileManager.default.temporaryDirectory.appending(path: "PlainTeamPreview-\(UUID().uuidString)", directoryHint: .isDirectory)
        Task {
            guard let preview = backend as? PreviewBackend else { return }
            await preview.debugPlainTeamChatStartedAgain(
                conversationID: id, accountID: account, accountKey: "preview", date: Date() - (isNew ? 0 : 60), cleared: false, alone: true
            )
            guard isNew else { return }
            try? await Task.sleep(for: .seconds(12))
            await preview.debugPlainTeamChatStartedAgain(
                conversationID: id, accountID: account, accountKey: "preview", welcome: "Hey, this is Plain Team. Ask anything about Plain.",
                asMessage: true, alone: true
            )
        }
    }

    /// Preview only (tests): a new DM's list publish waits until `false` releases it.
    public func debugPreviewHoldNewDMList(_ hold: Bool) async {
        await (backend as? PreviewBackend)?.debugHoldNewDMList(hold)
    }

    /// Preview only (tests): whether a new DM's list publish is being held now.
    public func debugPreviewHoldsNewDM() async -> Bool {
        await (backend as? PreviewBackend)?.heldNewDMList ?? false
    }

    /// Preview only (tests): Accept on a key change row fails, as on a full disk, until `false`.
    public func debugPreviewRefuseAccept(_ refuse: Bool) async {
        await (backend as? PreviewBackend)?.debugRefuseAccept(refuse)
    }

    /// Preview only (tests): a message comes for a chat (`BrowserViewController.startOnScreenProbeIfAsked`).
    public func debugPreviewArrive(in conversationID: String) async {
        await (backend as? PreviewBackend)?.debugArrive(in: conversationID)
    }

    /// Preview only (tests): a friend's key change waits in a DM; its conversation id.
    public func debugPreviewKeyChange() async -> String? {
        await (backend as? PreviewBackend)?.debugKeyChange()
    }

    /// Preview only (tests): a friend with no chat yet; its account id.
    public func debugPreviewFriendWithoutChat() async -> String? {
        await (backend as? PreviewBackend)?.debugFriendWithoutChat()
    }

    /// Preview only (tests): the chat with Plain Team (`accountID`, its pinned key `accountKey`),
    /// deleted here and started again: listed, cleared, no message in it.
    /// `cleared: false`: never deleted, but empty since `date` (after Start Fresh).
    public func debugPreviewPlainTeamChatStartedAgain(
        conversationID: String, accountID: String, accountKey: String, date: Date = Date(), cleared: Bool = true
    ) async {
        await (backend as? PreviewBackend)?.debugPlainTeamChatStartedAgain(
            conversationID: conversationID, accountID: accountID, accountKey: accountKey, date: date, cleared: cleared
        )
    }

    /// Preview only (tests): the chat with Plain Team as it starts, its `welcome` at `date` its only
    /// message (`asMessage`: in its thread too, not only on its row).
    public func debugPreviewPlainTeamChat(
        conversationID: String, accountID: String, accountKey: String, welcome: String, date: Date, asMessage: Bool = false
    ) async {
        await (backend as? PreviewBackend)?.debugPlainTeamChatStartedAgain(
            conversationID: conversationID, accountID: accountID, accountKey: accountKey, welcome: welcome, date: date, asMessage: asMessage
        )
    }
    #endif
}

/// The fixtures behind `MessagesService.preview()`. Times are relative to its creation, so
/// captures stay stable within a run.
actor PreviewBackend: MessagesBackend {
    static let me = MessagesAccount(id: "00000000-0000-7000-8000-000000000001", handle: "abe", memberNumber: 1)

    private struct Conversation {
        var summary: ConversationSummary
        var messages: [MessageItem]
        var isRequest = false
    }

    private var account: MessagesAccountState
    private var order: [String] = []
    private var byID: [String: Conversation] = [:]
    private var outgoingWaiting: Set<String> = []
    /// Friends whose chat was deleted: still friends (api §8 "Friends").
    private var friendsWithoutChats: [Friend] = []
    private var blocked: Set<String> = []
    private var drafts: [String: String] = [:]
    /// Plain Team's pinned key: none, unless a test gives the preview a chat with it.
    private var plainTeamKey: String?

    func plainTeamAccountKey() async -> String? { plainTeamKey }
    private var receipts = true
    private var groupMembers: [String: [GroupMember]] = [:]
    private var groupPhotos: [String: ProfilePhotoFile] = [:]
    private var method: SignInMethod?
    private var profile = MessagesProfile()
    private nonisolated let latestProfile = Mutex(MessagesProfile())
    private var minted: [Invite] = []
    private var continuations: [UUID: AsyncStream<MessagesBackendEvent>.Continuation] = [:]
    private let directory: [String: Friend]
    private let start = Date()

    init(signedIn: Bool) {
        account = signedIn ? .ready(Self.me) : .signedOut
        let people = [
            Friend(id: Self.id(2), handle: "ana", name: "Ana"),
            Friend(id: Self.id(3), handle: "ben", name: "Ben"),
            Friend(id: Self.id(4), handle: "carla"),
            Friend(id: Self.id(5), handle: "dario", name: "Dario"),
            Friend(id: Self.id(6), handle: "eli", name: "Eli"),
            Friend(id: Self.id(7), handle: "fran", name: "Fran"),
        ]
        directory = Dictionary(uniqueKeysWithValues: people.map { ($0.handle, $0) })
        if signedIn { Self.seed(into: &byID, order: &order, people: people, start: start) }
    }

    private static func id(_ n: Int) -> String { String(format: "00000000-0000-7000-8000-%012d", n) }

    private static func seed(into byID: inout [String: Conversation], order: inout [String], people: [Friend], start: Date) {
        let me = MessageItem.Sender(accountID: Self.me.id, handle: Self.me.handle, isMe: true)
        func sender(_ f: Friend) -> MessageItem.Sender { .init(accountID: f.id, handle: f.handle, name: f.name, isMe: false) }
        var counter = 100
        func message(
            _ conversation: String, _ from: MessageItem.Sender, minutesAgo: Double, _ content: MessageItem.Content,
            delivery: MessageItem.Delivery? = nil, reply: MessageItem.ReplyQuote? = nil, reactions: [MessageItem.Reaction] = [],
            edits: [String] = []
        ) -> MessageItem {
            counter += 1
            return MessageItem(
                id: Self.id(counter), conversationID: conversation, sender: from, sentAt: start.addingTimeInterval(-minutesAgo * 60),
                content: content, reply: reply, reactions: reactions, delivery: from.isMe ? (delivery ?? .read) : nil,
                editCount: edits.count, editHistory: edits, canEdit: from.isMe && minutesAgo < 15 && content.isText,
                canUnsend: from.isMe && minutesAgo < 24 * 60
            )
        }
        func add(_ id: String, _ kind: ConversationSummary.Kind, title: String, peer: Friend?, members: Int, unread: Int = 0,
                 muted: Date? = nil, request: Bool = false, _ messages: [MessageItem]) {
            let last = messages.last
            var peer = peer
            peer?.conversationID = id
            byID[id] = Conversation(
                summary: ConversationSummary(
                    id: id, kind: kind, title: title, peer: peer, memberCount: members, preview: last.map(Self.preview),
                    previewIsOwn: last?.sender.isMe ?? false, previewDelivery: last?.delivery,
                    lastActivity: last?.sentAt ?? start, unreadCount: unread, mutedUntil: muted
                ),
                messages: messages, isRequest: request
            )
            byID[id]?.summary.hiddenMessageIDs = Set(messages.filter(\.isHidden).map(\.id))
            order.append(id)
        }

        let ana = people[0], ben = people[1], carla = people[2], dario = people[3], eli = people[4]
        let reel = MessageCard(
            url: URL(string: "https://www.instagram.com/reel/C8fixture01/")!, caption: "Sunday light on the ridge. Worth the climb.",
            authorName: "Ridge Lines", handle: "ridgelines", isVideo: true, durationSeconds: 42, imageAspect: 9.0 / 16.0
        )
        let video = MessageCard(
            url: URL(string: "https://www.youtube.com/watch?v=fixture0001")!, title: "How a mechanical watch works",
            authorName: "Slow Machines", isVideo: true, durationSeconds: 611, imageAspect: 16.0 / 9.0
        )

        let c1 = id(21)
        let first = message(c1, sender(ana), minutesAgo: 190, .text("Are you still coming Saturday?"))
        var thread1 = [
            first,
            message(c1, me, minutesAgo: 188, .text("Yes. I'll bring the bread."), reply: .init(messageID: first.id, sender: first.sender, text: first.text),
                    reactions: [.init(emoji: "❤️", count: 1, includesMe: false, senders: [ana.id])]),
            message(c1, sender(ana), minutesAgo: 186, .card(reel, text: "This is the trail I meant")),
            message(c1, me, minutesAgo: 185, .text("That view. Okay, I'm in for the long route."), edits: ["That view. Okay I'm in"]),
            message(c1, sender(ana), minutesAgo: 60, .unsent),
        ]
        // A long history, so paging and scroll have something to do.
        let lines = [
            "Did you see the forecast?", "Clear until four, then wind.", "Then we start early.", "Seven at the car park?",
            "Seven works.", "I'll take the stove.", "And coffee. Please.", "Obviously.",
        ]
        let history = (0..<160).map { i in
            message(c1, i % 3 == 0 ? me : sender(ana), minutesAgo: 3000 - Double(i) * 12, .text(lines[i % lines.count]))
        }
        thread1 = history + thread1
        thread1.append(message(c1, sender(ana), minutesAgo: 4, .text("Leaving now, see you in ten")))
        thread1.append(message(c1, sender(ana), minutesAgo: 3, .text("Bring the good olive oil 🫒")))
        add(c1, .dm, title: "Ana", peer: ana, members: 2, unread: 2, thread1)

        let c2 = id(22)
        add(c2, .dm, title: "Ben", peer: ben, members: 2, [
            message(c2, sender(ben), minutesAgo: 400, .card(video, text: nil)),
            message(c2, me, minutesAgo: 395, .text("Watching this tonight"), delivery: .delivered),
            message(c2, me, minutesAgo: 9, .text("Okay that was great. The escapement part especially."), delivery: .sent),
        ])

        let c3 = id(23)
        add(c3, .group, title: "Saturday hike", peer: nil, members: 4, muted: .distantFuture, [
            message(c3, sender(dario), minutesAgo: 1500, .text("Who has the map?")),
            message(c3, sender(ana), minutesAgo: 1490, .text("Me. And a spare.")),
            message(c3, me, minutesAgo: 1480, .text("I have the car until Sunday.")),
            message(c3, sender(eli), minutesAgo: 1300, .text("Count me in"),
                    reactions: [
                        .init(emoji: "👍", count: 2, includesMe: true, senders: [Self.me.id, ana.id]),
                        .init(emoji: "❤️", count: 1, includesMe: false, senders: [dario.id]),
                    ]),
        ])

        let c4 = id(24)
        add(c4, .dm, title: "Dario", peer: dario, members: 2, [
            message(c4, me, minutesAgo: 2900, .text("Sent you the address"), delivery: .failed),
        ])

        let c5 = id(25)
        add(c5, .dm, title: "carla", peer: carla, members: 2, request: true, [
            message(c5, sender(carla), minutesAgo: 30, .text("Hi, it's Carla from the climbing gym. Ana gave me your handle.")),
        ])
    }

    static func preview(_ item: MessageItem) -> String {
        switch item.content {
        case .text(let t): t
        case .card(let card, let text): text ?? card.title ?? card.caption ?? card.url.host() ?? "Link"
        case .media(let items, let text): text ?? (items.count == 1 ? (items[0].kind == .video ? "Video" : "Photo") : "\(items.count) Photos")
        case .file(let file, let text): text ?? file.name ?? "File"
        case .unsent: "Message unsent"
        case .unreadable: "Message could not be decrypted"
        case .unsupported: "Update Plain to see this message."
        case .notice: ""
        }
    }

    // MARK: Events

    nonisolated func events() -> AsyncStream<MessagesBackendEvent> {
        AsyncStream { continuation in
            let key = UUID()
            continuation.onTermination = { _ in Task { await self.remove(key) } }
            Task { await self.add(key, continuation) }
        }
    }

    private func add(_ key: UUID, _ continuation: AsyncStream<MessagesBackendEvent>.Continuation) {
        continuations[key] = continuation
        continuation.yield(.account(account))
        continuation.yield(.connection(account.isReady ? .connected : .offline))
        continuation.yield(.signInMethod(account.account == nil ? nil : method ?? .development))
        continuation.yield(.profile(profile))
        continuation.yield(.codeFingerprint(account.isReady ? "cHJldmlld19maW5nZXJwcg" : nil))
        publishLists()
    }

    private func remove(_ key: UUID) { continuations[key] = nil }

    private func emit(_ event: MessagesBackendEvent) {
        if case .profile(let value) = event {
            latestProfile.withLock { $0 = value }
        }
        for c in continuations.values { c.yield(event) }
    }

    private func publishLists() {
        let all = order.compactMap { byID[$0] }
        let accepted = all.filter { !$0.isRequest }.map { conversation -> ConversationSummary in
            var s = conversation.summary
            s.draft = drafts[s.id].flatMap { $0.isEmpty ? nil : $0 }
            s.isWaitingForAccept = outgoingWaiting.contains(s.id)
            let peerBlocked = s.peer.map { blocked.contains($0.id) } ?? false
            s.peer?.isBlocked = peerBlocked
            return s
        }
        emit(.conversations(accepted.sorted { $0.lastActivity > $1.lastActivity }))
        emit(.requests(all.filter(\.isRequest).compactMap { c in
            c.summary.peer.map {
                FriendRequest(id: c.summary.id, direction: .incoming, from: $0, preview: c.summary.preview, receivedAt: c.summary.lastActivity)
            }
        }))
        var friends = accepted.compactMap(\.peer)
        friends += friendsWithoutChats.filter { person in !friends.contains { $0.id == person.id } }
        #if DEBUG
        friends += friendsWithoutChat.filter { person in !friends.contains { $0.id == person.id } }
        #endif
        emit(.friends(friends.sorted { $0.handle < $1.handle }))
        emit(.blocked(blocked))
    }

    private func touch(_ id: String) {
        guard var c = byID[id] else { return }
        let last = c.messages.last
        // Hidden messages: the line names only what it is, as the engine's does.
        let hiddenLine: String? = last.flatMap { item in
            if item.isHidden { return HiddenLines.message }
            guard c.summary.hidesMedia else { return nil }
            switch item.content {
            case .card: return HiddenLines.link
            case .file: return HiddenLines.file
            case .media(let items, _): return items.allSatisfy { $0.kind == .video } && !items.isEmpty ? HiddenLines.video : HiddenLines.photo
            default: return nil
            }
        }
        c.summary.preview = hiddenLine ?? last.map(Self.preview)
        c.summary.previewIsOwn = last?.sender.isMe ?? false
        c.summary.previewDelivery = last?.delivery
        // The marks, as the engine's list carries them: a Hide made here settles on them
        // (MessagesService.settle), as with the engine.
        c.summary.previewMessageID = last?.id
        c.summary.previewIsHidden = hiddenLine != nil
        c.summary.hiddenMessageIDs = Set(c.messages.filter(\.isHidden).map(\.id))
        if let last { c.summary.lastActivity = last.sentAt }
        byID[id] = c
        publishLists()
        emit(.messagesChanged(conversationID: id))
    }

    private func change(_ messageID: String, in conversationID: String, _ body: (inout MessageItem) throws -> Void) throws {
        guard var c = byID[conversationID], let index = c.messages.firstIndex(where: { $0.id == messageID }) else {
            throw MessagesError.notFound
        }
        try body(&c.messages[index])
        byID[conversationID] = c
        touch(conversationID)
    }

    #if DEBUG
    // MARK: Tests

    /// Recorded `setVisible` calls, in order (`MessagesAdapterTests`).
    private(set) var visibilityCallsForTests: [(visible: Bool, conversationID: String)] = []
    /// Recorded `setTyping` calls, in order (`MessagesAdapterTests`).
    private(set) var typingCallsForTests: [(typing: Bool, conversationID: String)] = []

    /// The conversation's history grown to `count` messages, older than what it holds: text
    /// short and long from its members and the user, every fifth with a reaction, every seventh a
    /// reply (the chat-send-scroll lane's cost tests: a long chat on the real adapter path).
    func growForTests(conversationID: String, to count: Int) {
        guard var c = byID[conversationID], c.messages.count < count else { return }
        let me = MessageItem.Sender(accountID: Self.me.id, handle: Self.me.handle, isMe: true)
        let people = directory.values.sorted { $0.handle < $1.handle }.prefix(3).map {
            MessageItem.Sender(accountID: $0.id, handle: $0.handle, name: $0.name, isMe: false)
        }
        let lines = [
            "On my way", "Did anyone check the weather for Sunday?", "Yes",
            "That makes sense. I think the second loop is better, the climb is shorter and the view at the top is the same.",
        ]
        let oldest = c.messages.first?.sentAt ?? start
        let added = count - c.messages.count
        var older: [MessageItem] = []
        older.reserveCapacity(added)
        for index in 0..<added {
            let from = index % 4 == 0 ? me : people[index % people.count]
            let reply = index % 7 == 6 ? older.last.map { MessageItem.ReplyQuote(messageID: $0.id, sender: $0.sender, text: $0.text) } : nil
            older.append(MessageItem(
                id: UUID().uuidString.lowercased(), conversationID: conversationID, sender: from,
                sentAt: oldest.addingTimeInterval(-Double(added - index) * 60), content: .text(lines[index % lines.count]), reply: reply,
                reactions: index % 5 == 2 ? [.init(emoji: "👍", count: 1, includesMe: false, senders: [people[0].accountID])] : [],
                delivery: from.isMe ? .read : nil
            ))
        }
        c.messages = older + c.messages
        byID[conversationID] = c
        touch(conversationID)
    }

    /// A message from one of the people comes in.
    @discardableResult
    func receiveForTests(_ content: MessageItem.Content, in conversationID: String) -> String? {
        guard var c = byID[conversationID], let person = directory.values.sorted(by: { $0.handle < $1.handle }).first else { return nil }
        let id = UUID().uuidString.lowercased()
        c.messages.append(MessageItem(
            id: id, conversationID: conversationID, sender: .init(accountID: person.id, handle: person.handle, name: person.name, isMe: false),
            sentAt: Date(), content: content
        ))
        byID[conversationID] = c
        touch(conversationID)
        return id
    }

    /// The user's newest message there.
    func lastOwnForTests(in conversationID: String) -> String? {
        byID[conversationID]?.messages.last { $0.sender.isMe }?.id
    }

    /// One of the user's messages as the server has it now (`.failed`: a send that did not go).
    func setDeliveryForTests(_ delivery: MessageItem.Delivery, messageID: String, in conversationID: String) {
        try? change(messageID, in: conversationID) { $0.delivery = delivery }
    }

    /// Running countdown override for `MessagesAdapterTests` (`countdownStart(in:)`).
    private var runningCountdownForTests: [String: RunningCountdown] = [:]

    /// A countdown running in the chat until `end`: another member's (`mine: false`), or this
    /// account's own.
    func setRunningCountdownEndForTests(_ end: Date?, mine: Bool = false, in conversationID: String) {
        let sender = mine ? Self.me.id : "00000000-0000-0000-0000-00000000a0a0"
        runningCountdownForTests[conversationID.lowercased()] = end.map {
            RunningCountdown(messageID: UUID().uuidString.lowercased(), start: Date(), end: $0, sender: sender)
        }
        touch(conversationID)
    }
    #endif

    // MARK: MessagesBackend

    nonisolated var apiBaseURL: URL { URL(string: "https://api.dev.plainbrowser.com")! }
    nonisolated var clientHeader: String { "ios/0/\(MessagesRules.protocolVersion)" }
    nonisolated var publishedProfile: MessagesProfile { latestProfile.withLock { $0 } }

    /// The fixtures have no server: every request is offline.
    func authorizedData(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        guard account.isReady else { throw MessagesError.notSignedIn }
        throw MessagesError.offline
    }

    func accountData(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        guard account.account != nil || account == .banned else { throw MessagesError.notSignedIn }
        throw MessagesError.offline
    }

    func setActive(_ active: Bool) {}

    func runningCountdown(conversationID: String) async -> RunningCountdown? {
        #if DEBUG
        if let running = runningCountdownForTests[conversationID.lowercased()], running.end > Date() {
            return running
        }
        #endif
        return nil
    }

    func appleNonce(purpose: AuthPurpose) throws -> String { Base64URL.encode(Crypto.random32()) }

    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?) throws {
        method = .apple
        signIn()
    }

    func signInForDevelopment(name: String) throws {
        method = .development
        signIn()
    }

    /// The fixtures' code is always 123456.
    func emailSignInStart(email: String) throws {}

    func emailSignInFinish(email: String, code: String) throws {
        guard code == "123456" else { throw MessagesError.server(code: "email_code_wrong") }
        method = .email
        signIn()
    }

    func emailReauthStart() throws {}
    func emailReauthFinish(code: String) throws {
        guard code == "123456" else { throw MessagesError.server(code: "email_code_wrong") }
    }

    func developmentEmailCode(email: String) throws -> String { "123456" }

    private func signIn() {
        account = .needsHandle(MessagesAccount(id: Self.me.id, handle: nil, memberNumber: Self.me.memberNumber, createdAt: start))
        emit(.account(account))
        emit(.signInMethod(method))
    }

    func checkHandle(_ handle: String) throws -> HandleAvailability {
        let h = handle.lowercased()
        if h.count < 3 || h.count > 20 { return .unavailable(.length) }
        if !h.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_") }) { return .unavailable(.characters) }
        return directory[h] == nil ? .available : .unavailable(.taken)
    }

    func setHandle(_ handle: String) throws {
        guard let current = account.account else { throw MessagesError.notSignedIn }
        if case .unavailable(let reason) = try checkHandle(handle) { throw MessagesError.handleUnavailable(reason) }
        account = .ready(MessagesAccount(id: current.id, handle: handle.lowercased(), memberNumber: current.memberNumber, createdAt: current.createdAt))
        emit(.account(account))
        emit(.codeFingerprint("cHJldmlld19maW5nZXJwcg"))
        emit(.connection(.connected))
    }

    func signOut() {
        account = .signedOut
        byID = [:]
        order = []
        drafts = [:]
        method = nil
        profile = MessagesProfile()
        emit(.account(account))
        emit(.signInMethod(nil))
        emit(.profile(profile))
        emit(.codeFingerprint(nil))
        emit(.connection(.offline))
        publishLists()
    }

    func registerPushToken(_ token: Data, sandbox: Bool) {}

    func lookUp(handle: String) throws -> Friend {
        guard var friend = directory[handle.lowercased()] else { throw MessagesError.notFound }
        friend.conversationID = byID.values.first { $0.summary.peer?.id == friend.id }?.summary.id
        friend.isBlocked = blocked.contains(friend.id)
        return friend
    }

    func openConversation(withAccount accountID: String) throws -> String {
        if let existing = byID.values.first(where: { $0.summary.peer?.id == accountID }) { return existing.summary.id }
        guard var friend = directory.values.first(where: { $0.id == accountID }) else { throw MessagesError.notFound }
        let id = UUID().uuidString.lowercased()
        friend.conversationID = id
        byID[id] = Conversation(
            summary: ConversationSummary(id: id, kind: .dm, title: friend.shownName, peer: friend, lastActivity: Date()),
            messages: []
        )
        order.append(id)
        outgoingWaiting.insert(id)
        #if DEBUG
        // A test holds the list a beat behind the new DM's id, as the engine's next publish is.
        if holdsNewDMList {
            heldNewDMList = true
            return id
        }
        #endif
        publishLists()
        return id
    }

    #if DEBUG
    /// Test hooks (`MessagesService.debugPreview…`): a new DM's list publish waits until released,
    /// and a person from the directory is a friend with no chat yet.
    private var holdsNewDMList = false
    private(set) var heldNewDMList = false
    private var friendsWithoutChat: [Friend] = []

    private var debugRefusesAccept = false

    func debugRefuseAccept(_ refuse: Bool) { debugRefusesAccept = refuse }

    /// A key change waits in the first DM: its conversation.
    func debugKeyChange() -> String? {
        guard let id = order.first(where: { byID[$0]?.summary.peer != nil && byID[$0]?.isRequest == false }), let peer = byID[id]?.summary.peer else { return nil }
        byID[id]?.summary.keyChanged = [peer]
        byID[id]?.messages.append(MessageItem(
            id: UUID().uuidString.lowercased(), conversationID: id, sender: .init(accountID: peer.id, handle: peer.handle, name: peer.name, isMe: false),
            sentAt: Date(), content: .notice(.keyChanged(.init(isPending: true, changeID: "change")))
        ))
        touch(id)
        emit(.messagesChanged(conversationID: id))
        publishLists()
        return id
    }

    func debugHoldNewDMList(_ hold: Bool) {
        holdsNewDMList = hold
        if !hold, heldNewDMList {
            heldNewDMList = false
            publishLists()
        }
    }

    func debugPlainTeamChatStartedAgain(
        conversationID: String, accountID: String, accountKey: String, welcome: String? = nil, date: Date = Date(), asMessage: Bool = false,
        cleared: Bool = true, alone: Bool = false
    ) {
        // After Start Fresh this device never got its profile, so no name either.
        let peer = Friend(id: accountID, handle: "plain.team", name: cleared || welcome != nil ? "Plain Team" : nil, conversationID: conversationID)
        var summary = ConversationSummary(id: conversationID, kind: .dm, title: peer.shownName, peer: peer, preview: welcome, lastActivity: date)
        summary.wasCleared = welcome == nil && cleared
        order.removeAll { alone || $0 == conversationID }
        let hello = asMessage ? welcome.map {
            MessageItem(
                id: UUID().uuidString.lowercased(), conversationID: conversationID,
                sender: .init(accountID: accountID, handle: "plain.team", name: "Plain Team", isMe: false), sentAt: date, content: .text($0)
            )
        } : nil
        byID[conversationID] = Conversation(summary: summary, messages: hello.map { [$0] } ?? [])
        order.append(conversationID)
        plainTeamKey = accountKey
        publishLists()
    }

    func debugFriendWithoutChat() -> String? {
        let chatting = Set(byID.values.compactMap { $0.summary.peer?.id })
        guard let person = directory.values.sorted(by: { $0.handle < $1.handle }).first(where: { !chatting.contains($0.id) && !blocked.contains($0.id) }) else { return nil }
        friendsWithoutChat.append(person)
        publishLists()
        return person.id
    }
    #endif

    func accept(requestID: String) throws {
        guard byID[requestID] != nil else { throw MessagesError.notFound }
        byID[requestID]?.isRequest = false
        publishLists()
    }

    func delete(requestID: String) throws {
        guard byID[requestID] != nil else { throw MessagesError.notFound }
        byID[requestID] = nil
        order.removeAll { $0 == requestID }
        publishLists()
    }

    func setBlocked(_ isBlocked: Bool, accountID: String) throws {
        if isBlocked { blocked.insert(accountID) } else { blocked.remove(accountID) }
        // A blocked request leaves Requests.
        if isBlocked, let request = byID.values.first(where: { $0.isRequest && $0.summary.peer?.id == accountID }) {
            byID[request.summary.id] = nil
            order.removeAll { $0 == request.summary.id }
        }
        publishLists()
    }

    func acceptKeyChange(accountID: String, changeID: String) throws {
        #if DEBUG
        if debugRefusesAccept { throw MessagesError.server(code: "internal") }
        #endif
        for id in order {
            guard var entry = byID[id], entry.summary.keyChanged.contains(where: { $0.id == accountID }) else { continue }
            entry.summary.keyChanged.removeAll { $0.id == accountID }
            for index in entry.messages.indices {
                if entry.messages[index].sender.accountID == accountID, case .notice(.keyChanged(var change)) = entry.messages[index].content {
                    change.isPending = false
                    entry.messages[index].content = .notice(.keyChanged(change))
                }
            }
            byID[id] = entry
            emit(.messagesChanged(conversationID: id))
        }
        publishLists()
    }

    // MARK: Passkeys, Delete Account, profile, share profile, invites

    func passkeySignInBegin(purpose: AuthPurpose) -> PasskeyChallenge {
        PasskeyChallenge(challengeID: "preview", challenge: Crypto.random32(), rpID: "dev.plainbrowser.com")
    }

    func passkeySignInFinish(
        challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data,
        userHandle: Data?
    ) {
        method = .passkey
        if !account.isReady { signIn() }
    }

    func passkeyRegisterBegin(inviteCode: String?) throws -> PasskeyRegistrationChallenge {
        guard let inviteCode, !inviteCode.isEmpty else { throw MessagesError.inviteRequired }
        return PasskeyRegistrationChallenge(
            challengeID: "preview", challenge: Crypto.random32(), rpID: "dev.plainbrowser.com",
            userID: Crypto.random32().prefix(16), userName: "Plain"
        )
    }

    func passkeyRegisterFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data) {
        method = .passkey
        signIn()
    }

    func deleteAccount() { signOut() }
    func replaceAccountKey() {}
    func retrySetup() {}
    func clearSessionEnd() {}
    func confirmAccountSwitch() {}
    func cancelAccountSwitch() {}
    func backgroundRefresh() {}

    // Use Another Device: the fixtures' answers (key-recovery-design §4).
    func refreshJoinAvailability() { emit(.joinAvailability(PreviewJoin.availability)) }

    func startJoinCode(isPad: Bool) async {
        emit(.joinCode(.code(text: PreviewJoin.sampleCode, generation: 1, didFail: false)))
        guard PreviewJoin.autoAllow else { return }
        try? await Task.sleep(for: .seconds(PreviewJoin.autoAllowAfter))
        emit(.joinCode(.bringing))
        try? await Task.sleep(for: .seconds(1.2))
        emit(.joinCode(.idle))
        PreviewJoin.finish(self)
    }

    func stopJoinCode() { emit(.joinCode(.idle)) }

    /// The fixture's scan landed: Messages is ready, the chats there.
    func finishPreviewJoin() {
        account = .ready(Self.me)
        emit(.account(account))
    }
    func refreshLiveJoins() {
        if PreviewJoin.pendingRow {
            emit(.pendingJoins([PendingJoin(id: "preview-join", isPad: false, expiresAt: Date().addingTimeInterval(600))]))
        }
    }

    func inspectJoin(text: String) throws(JoinRefusal) -> JoinRequest {
        if let refusal = PreviewJoin.refusal { throw refusal }
        return JoinRequest(joinID: "preview-join", isPad: false, text: text)
    }

    func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome {
        try? await Task.sleep(for: .seconds(1.5))
        emit(.pendingJoins([]))
        return .done
    }

    func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) {}

    func setProfile(_ value: MessagesProfile) {
        profile = value
        emit(.profile(value))
    }

    func declineProfileName() {
        profile.needsName = false
        emit(.profile(profile))
    }

    func check(handle: String, k: String?, scanned: Bool) throws -> PersonCheck {
        let friend = try lookUp(handle: handle)
        let state: PersonCheck.State = friend.isBlocked ? .blocked : friend.conversationID == nil ? .new : .contact
        return PersonCheck(friend: friend, verified: scanned && k != nil, state: state, token: friend.id)
    }

    func add(_ check: PersonCheck, n: String?) throws -> String {
        guard check.state == .new || check.state == .contact else { throw MessagesError.notAllowed }
        return try openConversation(withAccount: check.friend.id)
    }

    func makeCodeNonce() -> String { Base64URL.encode(Crypto.random32().prefix(16)) }

    nonisolated func scans() -> AsyncStream<CodeScan> { AsyncStream { _ in } }
    func allowNearbyMeetCode(_ code: String) {}
    nonisolated func accepts() -> AsyncStream<String> { AsyncStream { _ in } }
    func peerAccepted(accountID: String) -> Bool? { true }
    func addFromNearby(_ check: PersonCheck, meetCode: String) throws -> String { try add(check, n: nil) }

    func previewInvite(code: String) throws -> InvitePreview {
        let digits = code.filter { $0.isLetter || $0.isNumber }
        guard digits.count == 12 else { throw MessagesError.notFound }
        return .valid(inviterHandle: "ana")
    }

    func invites() -> InviteAllowance {
        InviteAllowance(validCount: minted.count, canMint: minted.count < 3, reason: minted.count < 3 ? nil : .limit)
    }

    func mintInvite() throws -> Invite {
        guard minted.count < 3 else { throw MessagesError.server(code: "invite_limit") }
        let code = String((0..<12).map { _ in "0123456789ABCDEFGHJKMNPQRSTVWXYZ".randomElement()! })
        let invite = Invite(
            id: UUID().uuidString, code: code, url: URL(string: "https://dev.plainbrowser.com/join#\(code)"),
            expiresAt: Date().addingTimeInterval(7 * 86400)
        )
        minted.append(invite)
        return invite
    }

    func blockedPeople() -> [Friend] {
        blocked.sorted().map { id in
            var friend = directory.values.first { $0.id == id } ?? Friend(id: id, handle: "")
            friend.isBlocked = true
            return friend
        }
    }

    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile?, answers: [ReportedAnswer]
    ) throws -> Bool {
        if profile != nil, chosenMessageIDs.isEmpty { return true }
        guard let c = byID[conversationID], chosenMessageIDs.allSatisfy({ id in
            if let reaction = ReportedReactionID.parse(id) { return reportableReaction(reaction, conversationID: conversationID) != nil }
            return c.messages.contains { $0.id == id } || answers.contains { $0.id == id }
        }) else {
            throw MessagesError.notFound
        }
        return true
    }

    func reportableNoticeIDs(in conversationID: String) -> Set<String> {
        Set(byID[conversationID]?.messages.filter { message in
            switch message.content {
            case .notice(.renamed), .notice(.photoChanged): !message.sender.isMe
            default: false
            }
        }.map(\.id) ?? [])
    }

    func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) -> Date? {
        let reactor = reaction.reactorID.lowercased()
        guard let message = byID[conversationID]?.messages.first(where: { $0.id.lowercased() == reaction.messageID.lowercased() }),
              message.sender.accountID.lowercased() == reaction.authorID.lowercased(),
              message.reactions.contains(where: { $0.emoji == reaction.emoji && $0.senders.contains { $0.lowercased() == reactor } }),
              reactor != Self.me.id.lowercased()
        else { return nil }
        return message.sentAt
    }

    func readReceipts() -> Bool { receipts }
    func setReadReceipts(_ on: Bool) { receipts = on }
    func banRule() -> Int? { nil }

    // MARK: Groups

    func createGroup(name: String, memberAccountIDs: [String]) throws -> String {
        guard memberAccountIDs.count < MessagesService.maxGroupMembers, name.count <= 64 else { throw MessagesError.tooLong }
        let id = UUID().uuidString.lowercased()
        var summary = ConversationSummary(id: id, kind: .group, title: name.isEmpty ? "Group" : name, memberCount: memberAccountIDs.count + 1, lastActivity: Date())
        summary.isAdmin = true
        byID[id] = Conversation(summary: summary, messages: [])
        groupMembers[id] = [GroupMember(friend: Friend(id: Self.me.id, handle: Self.me.handle ?? ""), isAdmin: true, isMe: true)]
            + memberAccountIDs.map { account in
                GroupMember(friend: directory.values.first { $0.id == account } ?? Friend(id: account, handle: ""), isAdmin: false, isMe: false)
            }
        order.append(id)
        publishLists()
        return id
    }

    func members(conversationID: String) -> [GroupMember] {
        if let members = groupMembers[conversationID] { return members }
        guard let c = byID[conversationID] else { return [] }
        let me = GroupMember(friend: Friend(id: Self.me.id, handle: Self.me.handle ?? ""), isAdmin: c.summary.kind == .group, isMe: true)
        if let peer = c.summary.peer { return [me, GroupMember(friend: peer, isAdmin: false, isMe: false)] }
        // The fixture group: the people who wrote in it.
        var seen = Set([Self.me.id])
        let others = c.messages.compactMap { m -> GroupMember? in
            guard seen.insert(m.sender.accountID).inserted else { return nil }
            return GroupMember(friend: Friend(id: m.sender.accountID, handle: m.sender.handle ?? "", name: m.sender.name), isAdmin: false, isMe: false)
        }
        return [me] + others
    }

    func changeGroup(conversationID: String, change: GroupChange) throws {
        guard byID[conversationID] != nil else { throw MessagesError.notFound }
        var list = members(conversationID: conversationID)
        switch change {
        case .add(let ids):
            for id in ids where !list.contains(where: { $0.id == id }) {
                list.append(GroupMember(friend: directory.values.first { $0.id == id } ?? Friend(id: id, handle: ""), isAdmin: false, isMe: false))
            }
        case .remove(let ids): list.removeAll { ids.contains($0.id) }
        case .promote(let ids): for i in list.indices where ids.contains(list[i].id) { list[i].isAdmin = true }
        case .demote(let ids): for i in list.indices where ids.contains(list[i].id) { list[i].isAdmin = false }
        case .leave:
            try deleteConversation(conversationID: conversationID)
            groupMembers[conversationID] = nil
            return
        }
        groupMembers[conversationID] = list
        byID[conversationID]?.summary.memberCount = list.count
        publishLists()
    }

    func renameGroup(conversationID: String, name: String) throws -> Bool {
        guard byID[conversationID] != nil else { throw MessagesError.notFound }
        byID[conversationID]?.summary.title = name.isEmpty ? "Group" : name
        publishLists()
        return true
    }

    /// The fixtures' group photos, kept as files in the temporary folder (avatars read files).
    func setGroupPhoto(conversationID: String, jpeg: Data?) throws -> Bool {
        guard byID[conversationID] != nil else { throw MessagesError.notFound }
        if let jpeg {
            let id = Crypto.sha256(jpeg).hex
            let url = FileManager.default.temporaryDirectory.appending(path: "plain-preview-group-\(id).jpg")
            try? jpeg.write(to: url, options: .atomic)
            groupPhotos[conversationID.lowercased()] = ProfilePhotoFile(url: url, id: id)
        } else {
            groupPhotos[conversationID.lowercased()] = nil
        }
        // This one photo only: the people's photos stay.
        emit(.photo(id: ProfilePhotos.groupKey(conversationID), file: groupPhotos[conversationID.lowercased()]))
        return true
    }

    func messages(conversationID: String, limit: Int) -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64, newestPage: String?) {
        var all = byID[conversationID]?.messages ?? []
        // A quote of a hidden message says so, as the engine's do.
        let hidesMedia = byID[conversationID]?.summary.hidesMedia ?? false
        let hidden = Set(all.filter { item in
            if item.isHidden { return true }
            guard hidesMedia else { return false }
            switch item.content {
            case .card, .media, .file: return true
            default: return false
            }
        }.map(\.id))
        for index in all.indices where all[index].reply.map({ hidden.contains($0.messageID) }) == true { all[index].reply?.isHidden = true }
        let window = Array(all.suffix(limit))
        let page = min(limit, MessagesThread.pageSize)
        return (window, all.count > limit, Int64(all.count), window.count > page ? window[window.count - page].id : nil)
    }

    func sendDueNow(within seconds: TimeInterval) -> Bool { true }

    func conversationID(forPushThread thread: String) -> String? { nil }

    func pushedMessage(conversationID: String, seq: UInt64) -> PushedMessage { .missing }

    func keepNotificationReply(_ text: String, conversationID: String?, pushThread: String) -> Bool { false }

    func replyFromNotification(
        _ text: String, conversationID: String?, pushThread: String, originAccount: String?, answering: NotificationRows.Made?,
        within seconds: TimeInterval
    ) -> NotificationReplyOutcome { .notKept }

    @discardableResult
    func send(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) -> Bool {
        guard var c = byID[conversationID], let me = account.account else { return false }
        let quote = message.replyTo.flatMap { target in
            c.messages.first { $0.id == target }.map { MessageItem.ReplyQuote(messageID: target, sender: $0.sender, text: $0.text) }
        }
        c.messages.append(
            MessageItem(
                id: id, conversationID: conversationID, sender: .init(accountID: me.id, handle: me.handle, isMe: true),
                sentAt: sentAt,
                content: message.card.map { .card($0, text: message.text.isEmpty ? nil : message.text) } ?? .text(message.text),
                reply: quote, delivery: outgoingWaiting.contains(conversationID) ? .waitingForAccept : .sent,
                canEdit: message.card == nil, canUnsend: true
            )
        )
        byID[conversationID] = c
        drafts[conversationID] = nil
        touch(conversationID)
        return true
    }

    func retry(messageID: String, conversationID: String) {
        try? change(messageID, in: conversationID) { $0.delivery = .sent }
    }

    func edit(messageID: String, conversationID: String, text: String, mentions: [OutgoingMention]) throws {
        guard text.unicodeScalars.count <= MessagesRules.maxTextScalars else { throw MessagesError.tooLong }
        try change(messageID, in: conversationID) { item in
            guard item.canEdit, case .text(let old) = item.content else { throw MessagesError.tooLate }
            item.editHistory.append(old)
            item.editCount += 1
            item.content = .text(text)
            item.canEdit = item.editCount < MessagesRules.maxEdits
        }
    }

    func unsend(messageID: String, conversationID: String) throws {
        _ = try unsendOutcome(messageID: messageID, conversationID: conversationID)
    }

    @discardableResult
    func unsendOutcome(messageID: String, conversationID: String) throws -> Bool {
        try change(messageID, in: conversationID) { item in
            guard item.canUnsend else { throw MessagesError.tooLate }
            item.content = .unsent
            item.reactions = []
            item.reply = nil
            item.canEdit = false
            item.canUnsend = false
        }
        return true
    }

    /// Who reacted with what (reaction-who), as the engine's read gives it: each reaction's people,
    /// in the order they reacted. Ids in lowercase, as the service passes them.
    func reactors(conversationID: String, messageID: String) -> [MessageItem.Reaction] {
        let conversation = byID[conversationID] ?? byID.first { $0.key.lowercased() == conversationID }?.value
        guard let item = conversation?.messages.first(where: { $0.id.lowercased() == messageID }) else { return [] }
        return item.reactions.compactMap { reaction in
            var reaction = reaction
            // Nobody this account blocked, as the engine's read.
            reaction.senders.removeAll { blocked.contains($0) }
            reaction.count = reaction.senders.count
            guard reaction.count > 0 else { return nil }
            reaction.people = reaction.senders.compactMap { id in
                if id == Self.me.id { return MessageItem.Sender(accountID: id, handle: Self.me.handle, isMe: true) }
                return directory.values.first { $0.id == id }.map { MessageItem.Sender(accountID: $0.id, handle: $0.handle, name: $0.name, isMe: false) }
            }
            return reaction
        }
    }

    func react(emoji: String?, messageID: String, conversationID: String) throws {
        let me = Self.me.id
        try change(messageID, in: conversationID) { item in
            var reactions = item.reactions.compactMap { r -> MessageItem.Reaction? in
                guard r.senders.contains(me) else { return r }
                var r = r
                r.senders.removeAll { $0 == me }
                r.count = r.senders.count
                r.includesMe = false
                return r.count == 0 ? nil : r
            }
            if let emoji {
                if let i = reactions.firstIndex(where: { $0.emoji == emoji }) {
                    reactions[i].senders.append(me)
                    reactions[i].count += 1
                    reactions[i].includesMe = true
                } else {
                    reactions.append(.init(emoji: emoji, count: 1, includesMe: true, senders: [me]))
                }
            }
            item.reactions = reactions
        }
    }

    func loadAttachment(messageID: String, index: Int, conversationID: String) {}

    func deleteLocally(messageID: String, conversationID: String) {
        _ = deleteLocallyOutcome(messageID: messageID, conversationID: conversationID)
    }

    @discardableResult
    func deleteLocallyOutcome(messageID: String, conversationID: String) -> Bool {
        let before = byID[conversationID]?.messages.count ?? 0
        byID[conversationID]?.messages.removeAll { $0.id == messageID }
        let removed = (byID[conversationID]?.messages.count ?? 0) < before
        if removed { touch(conversationID) }
        return removed
    }

    func draft(conversationID: String) -> String { drafts[conversationID] ?? "" }

    func setDraft(_ text: String, mentions: [OutgoingMention], conversationID: String) {
        drafts[conversationID] = text.isEmpty ? nil : text
        publishLists()
    }

    func markRead(conversationID: String) {
        guard byID[conversationID]?.summary.unreadCount != 0 else { return }
        byID[conversationID]?.summary.unreadCount = 0
        publishLists()
    }

    #if DEBUG
    /// A message comes from someone else, read at once only while its chat is on screen, as with the
    /// engine.
    func debugArrive(in conversationID: String) {
        if !visibleForTests.contains(conversationID) { byID[conversationID]?.summary.unreadCount += 1 }
        _ = receiveForTests(.text("Are you there?"), in: conversationID)
    }
    private var visibleForTests: Set<String> = []
    #endif

    func setVisible(_ visible: Bool, conversationID: String, order: Int?) {
        #if DEBUG
        visibilityCallsForTests.append((visible, conversationID))
        if visible { visibleForTests.insert(conversationID) } else { visibleForTests.remove(conversationID) }
        #endif
        if visible { markRead(conversationID: conversationID) }
    }

    func setTyping(_ typing: Bool, conversationID: String) {
        #if DEBUG
        typingCallsForTests.append((typing, conversationID))
        #endif
    }

    func setMuted(until: Date?, conversationID: String) throws {
        guard byID[conversationID] != nil else { throw MessagesError.notFound }
        byID[conversationID]?.summary.mutedUntil = until
        publishLists()
    }

    func setPinned(_ pinned: Bool, conversationID: String) {
        guard byID[conversationID]?.summary.isPinned != pinned else { return }
        let next = (byID.values.compactMap(\.summary.pinOrder).max() ?? -1) + 1
        byID[conversationID]?.summary.isPinned = pinned
        byID[conversationID]?.summary.pinOrder = pinned ? next : nil
        publishLists()
    }

    func setPinOrder(_ conversationIDs: [String]) {
        let pins = byID.values.filter { $0.summary.pinOrder != nil }.sorted { $0.summary.pinOrder! < $1.summary.pinOrder! }.map(\.summary.id)
        for (i, id) in MessagesEngine.orderedPins(pins, by: conversationIDs).enumerated() {
            byID[id]?.summary.pinOrder = i
        }
        publishLists()
    }

    func setMarkedUnread(_ unread: Bool, conversationID: String) {
        byID[conversationID]?.summary.isMarkedUnread = unread
        publishLists()
    }

    func setHidesMedia(_ on: Bool, conversationID: String) -> Bool {
        guard byID[conversationID] != nil else { return false }
        byID[conversationID]?.summary.hidesMedia = on
        touch(conversationID)
        return true
    }

    func setHidden(_ hidden: Bool, messageID: String, conversationID: String) -> Bool {
        // A message this backend does not hold: nothing was written (a Hide stays covered).
        guard let index = byID[conversationID]?.messages.firstIndex(where: { $0.id == messageID }) else { return false }
        byID[conversationID]?.messages[index].isHidden = hidden
        touch(conversationID)
        return true
    }

    // The preview world has no gallery of its own: the interface's fixtures model has one.
    func galleryPage(_ tab: GalleryTab, conversationID: String, after cursor: GalleryCursor?, includeHidden: Bool) -> GalleryPage {
        GalleryPage(items: [], next: nil)
    }

    func galleryPinned(_ tab: GalleryTab, conversationID: String, includeHidden: Bool) -> [GalleryItem] { [] }

    func galleryItem(key: String, conversationID: String) -> GalleryItem? { nil }

    func setGalleryPinned(_ pinned: Bool, key: String, conversationID: String) -> Bool { false }

    func packageMentions(key: String) -> [PackageMention] { [] }

    func deleteConversation(conversationID: String) throws {
        // A friend stays one with no chat (api §8 "Friends"), as the engine keeps the server's list.
        if let c = byID[conversationID], !c.isRequest, !outgoingWaiting.contains(conversationID), c.summary.kind == .dm, var peer = c.summary.peer {
            peer.conversationID = nil
            friendsWithoutChats.removeAll { $0.id == peer.id }
            friendsWithoutChats.append(peer)
        }
        byID[conversationID] = nil
        order.removeAll { $0 == conversationID }
        drafts[conversationID] = nil
        publishLists()
    }
}

extension MessageItem.Content {
    var isText: Bool { if case .text = self { true } else { false } }
}
