#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
@testable import Messages
import MessagesCore
import Observation
@testable import ShellUI
import Testing
import UIKit

@MainActor
struct MessagesAdapterTests {
    private final class Flag { var value = false }

    init() { MainHeartbeat.start() }
    /// Main-actor isolated, so a `@Sendable` closure may hold it.
    @MainActor private final class MainFlag { var value = false }

    /// The deadline only guards against a hang (30 s for our own pipelines, docs/testing.md); a
    /// wait that runs out says where it was.
    private func until(fileID: String = #fileID, line: Int = #line, _ condition: @MainActor () -> Bool) async {
        let start = ContinuousClock.now, deadline = start + .seconds(30)
        // The longest time the main actor went without coming back to this wait: whether it was
        // starved or saw nothing change.
        var polls = 0, last = start, longestGap = Duration.zero
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            let now = ContinuousClock.now
            longestGap = max(longestGap, now - last)
            last = now
            polls += 1
        }
        if !condition() {
            Issue.record("the wait at \(fileID):\(line) ran out after 30 s (\(polls) poll intervals, the longest poll gap \(longestGap))")
        }
    }

    /// Its timer's waits end when the test's clock passes them, or when their task is cancelled.
    @MainActor private final class CountdownClock {
        var now = Date()
        private var waiting: [UUID: (until: Date, resume: CheckedContinuation<Void, Never>)] = [:]
        func waits(until date: Date) -> Bool { waiting.values.contains { $0.until >= date } }

        func wait(_ seconds: TimeInterval) async {
            let until = now.addingTimeInterval(seconds), id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume() } else { waiting[id] = (until, continuation) }
                }
            } onCancel: {
                Task { @MainActor in self.waiting.removeValue(forKey: id)?.resume.resume() }
            }
        }

        func advance(by seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
            let due = waiting.filter { $0.value.until <= now }
            for (id, waiter) in due {
                waiting[id] = nil
                waiter.resume.resume()
            }
        }

        func end() {
            let all = waiting.values
            waiting = [:]
            for waiter in all { waiter.resume.resume() }
        }
    }

    /// Nothing waits on a phone that has its history, a chat not read from the store yet says
    /// nothing, and a connection that is gone is no wait.
    @Test func theHistoryWaitFollowsTheEngineAndTheConnection() async throws {
        let service = MessagesService.preview()
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        model.isActive = true
        await until { !model.conversations.isEmpty && service.connection != .offline }
        let chat = try #require(model.conversations.first?.id)
        #expect(model.historyWait == nil)

        service.apply(.history(.coming))
        #expect(model.historyWait == .coming)
        #expect(model.historyWait(in: chat) == nil, "not read from the store yet")
        _ = model.messages(in: chat)
        await until { model.historyWait(in: chat) == .coming }

        service.apply(.history(.stopped))
        #expect(model.historyWait == .held(.unreachable))
        service.apply(.history(.coming))
        let connection = service.connection
        service.apply(.connection(.offline))
        #expect(model.historyWait == .held(model.connection) && model.connection != .online)
        service.apply(.connection(connection))
        #expect(model.historyWait == .coming)
        service.apply(.history(.here))
        #expect(model.historyWait(in: chat) == .coming, "the open chat has not read what came yet")
        await until { model.historyWait == nil && model.historyWait(in: chat) == nil }
    }

    #if DEBUG
    /// The engine's id can come before the list's publish, and the screen opens only what the list
    /// knows. The preview holds that publish until the start says it waits for the list, so the
    /// race is forced.
    @Test func aFirstChatOpensOnceTheListHasIt() async throws {
        let service = MessagesService.preview()
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let account = try #require(await service.debugPreviewFriendWithoutChat())
        let friend = try #require(UUID(uuidString: account))
        await until { model.friends.contains { $0.id == friend } }
        await service.debugPreviewHoldNewDMList(true)
        var answered = false
        // What the screen sees the moment the start answers.
        let start = Task { () -> (UUID?, Bool) in
            let id = await model.startConversation(with: [friend], name: nil)
            answered = true
            return (id, id.map { model.summary($0) != nil } ?? false)
        }
        await until { answered || model.debugWaitsForList == 1 }
        #expect(await service.debugPreviewHoldsNewDM(), "the DM was made and its list held")
        await service.debugPreviewHoldNewDMList(false)
        let (id, listedThen) = await start.value
        #expect(id != nil, "the start answered with the chat")
        #expect(listedThen, "the list had the chat when the start answered, so the screen opens it")
        #expect(model.failure == nil)
    }

    /// Its row still asks, and the next tap works.
    @Test func aRefusedAcceptSaysSoAndStillAsks() async throws {
        let service = MessagesService.preview()
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let chat = try #require(await service.debugPreviewKeyChange().flatMap(UUID.init(uuidString:)))
        func row() -> ChatMessage? { model.messages(in: chat).last { $0.kind == .keyChange } }
        await until { row()?.keyChange?.isPending == true }
        let person = try #require(row()?.sender), change = try #require(row()?.keyChange)
        await service.debugPreviewRefuseAccept(true)
        let screen = MessagesViewController(model: model, style: .fullScreen)
        screen.loadViewIfNeeded()
        // `ToastView.fill`. The label keeps the sentence once the toast has gone, so a wait that
        // comes back late on a loaded Mac still reads it.
        func said() -> String? {
            func first<V: UIView>(_: V.Type, in view: UIView) -> V? {
                (view as? V) ?? view.subviews.lazy.compactMap { first(V.self, in: $0) }.first
            }
            return first(ToastView.self, in: screen.view).flatMap { first(UILabel.self, in: $0) }?.accessibilityLabel
        }
        model.acceptKeyChange(of: person.id, change: change, in: chat)
        await until { said() != nil }
        #expect(said() == MessagesWording.couldNot)
        #expect(row()?.keyChange == change, "the row lost its Accept")
        await service.debugPreviewRefuseAccept(false)
        model.acceptKeyChange(of: person.id, change: change, in: chat)
        await until { row()?.keyChange?.isPending == false }
        #expect(row()?.keyChange?.isPending == false)
    }

    /// The usual failure line, never a silent nothing.
    @Test func aFirstChatTheListNeverGetsSaysSo() async throws {
        let service = MessagesService.preview()
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        model.newChatListWait = .milliseconds(300)
        await until { !model.conversations.isEmpty }
        let account = try #require(await service.debugPreviewFriendWithoutChat())
        let friend = try #require(UUID(uuidString: account))
        await until { model.friends.contains { $0.id == friend } }
        await service.debugPreviewHoldNewDMList(true)
        let began = ContinuousClock.now
        let id = await model.startConversation(with: [friend], name: nil)
        #expect(await service.debugPreviewHoldsNewDM(), "the DM was made and its list held: the wait, not the making, failed")
        #expect(ContinuousClock.now - began >= .milliseconds(300), "it waited for the list")
        #expect(id == nil, "no chat to open")
        #expect(model.failure == .other, "the failure line")
        await service.debugPreviewHoldNewDMList(false)
    }
    #endif

    /// Remembered per account on this phone: a chat started again after a delete waits for no
    /// welcome; another account still does.
    @Test func theWelcomeIsRememberedPerAccount() {
        let defaults = UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!
        let model = MessagesServiceModel(service: .preview(), defaults: defaults)
        #expect(!model.teamWelcomed(account: "a"))
        model.noteTeamWelcomed(account: "a")
        #expect(model.teamWelcomed(account: "a"))
        #expect(!model.teamWelcomed(account: "b"), "another account has had none")
        let again = MessagesServiceModel(service: .preview(), defaults: defaults)
        #expect(again.teamWelcomed(account: "a"), "after a relaunch too")
    }

    /// Not "Waiting to send" because its thread was let go and read again before it loaded.
    @Test func sendsToFiveChatsAreAllSeenLeaving() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty && model.friends.count >= 2 }
        // More chats than the adapter keeps threads for (4).
        let pair = Array(model.friends.prefix(2).map(\.id))
        for name in ["One", "Two"] where model.conversations.count < 5 {
            _ = await model.startConversation(with: pair, name: name)
            await until { model.conversations.contains { $0.title == name } }
        }
        let chats = Array(model.conversations.prefix(5).map(\.id))
        try #require(chats.count == 5)
        let sent = chats.map { ($0, model.send(text: "Look", card: nil, replyingTo: nil, in: $0)) }
        model.holdThreads(chats)
        defer { model.releaseThreads(chats) }
        // As Send in Plain's confirmation reads them.
        func states() -> [ChatDelivery?] { sent.map { chat, id in model.messages(in: chat).first { $0.id == id }?.delivery } }
        await until { states().allSatisfy { $0 != nil && $0 != .sending } }
        #expect(states().allSatisfy { $0 == .sent }, "deliveries \(states())")
    }

    /// Found in a step, not by walking and copying the history.
    @Test func aHideWaitingInOneChatLeavesAnotherAlone() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { model.conversations.count >= 2 }
        let chats = Array(model.conversations.prefix(2).map(\.id))
        try #require(chats.count == 2)
        let (hiding, reading) = (chats[0], chats[1])
        await until { !model.messages(in: hiding).isEmpty && !model.messages(in: reading).isEmpty }
        let message = try #require(model.messages(in: hiding).last)
        _ = model.messages(in: reading)
        #expect(model.holdsHidden(in: reading) != nil, "the read did not know what it holds before the Hide")
        model.setHidden(true, message: message.id, in: hiding)
        _ = model.messages(in: reading)
        #expect(model.holdsHidden(in: reading) != nil, "a Hide in another chat made this one's read walk its history")
        #expect(model.messages(in: hiding).first { $0.id == message.id }?.isHidden == true, "the Hide did not show at once where it was made")
    }

    /// With one screen left, it does.
    @Test func twoScreensOnOneChatAreCounted() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let chat = try #require(model.conversations.first?.id)
        let first = UUID(), second = UUID()
        model.setVisible(true, conversation: chat, screen: first)
        model.setVisible(true, conversation: chat, screen: second)
        #expect(model.screensShowing[chat]?.count == 2)
        model.setVisible(false, conversation: chat, screen: first)
        #expect(model.screensShowing[chat]?.count == 1, "one window leaving counted both gone")
        model.setVisible(false, conversation: chat, screen: second)
        #expect(model.screensShowing[chat] == nil)
    }

    /// Only when the last screen closes may the backend hear that the chat is invisible or that
    /// typing stopped.
    @Test func closingOneOfTwoScreensDoesNotMarkTheChatInvisible() async throws {
        let backend = PreviewBackend(signedIn: true)
        let service = MessagesService(backend: backend)
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let chat = try #require(model.conversations.first?.id)
        let chatID = chat.uuidString.lowercased()
        // Actor calls queued from the main actor by `MessagesService`'s fire-and-forget tasks.
        func drainBackend() async {
            for _ in 0..<2 {
                await Task { @MainActor in _ = await backend.draft(conversationID: chatID) }.value
            }
        }

        let first = UUID(), second = UUID()
        model.setVisible(true, conversation: chat, screen: first)
        model.setVisible(true, conversation: chat, screen: second)
        model.setTyping(true, in: chat)
        await drainBackend()
        #expect(model.screensShowing[chat]?.count == 2)
        let shownCalls = await backend.visibilityCallsForTests.filter { $0.conversationID == chatID }
        #expect(shownCalls.contains { $0.visible }, "opening the chat did not tell the backend it is visible")

        model.setVisible(false, conversation: chat, screen: first)
        await drainBackend()
        #expect(model.screensShowing[chat]?.count == 1)
        let afterOneClose = await backend.visibilityCallsForTests.filter { $0.conversationID == chatID }
        #expect(!afterOneClose.contains { !$0.visible }, "closing one of two screens told the backend the chat is invisible")
        let typingAfterOneClose = await backend.typingCallsForTests.filter { $0.conversationID == chatID }
        #expect(!typingAfterOneClose.contains { !$0.typing }, "closing one of two screens cleared typing while the other screen still shows the chat")

        model.setVisible(false, conversation: chat, screen: second)
        await drainBackend()
        #expect(model.screensShowing[chat] == nil)
        let afterBothClosed = await backend.visibilityCallsForTests.filter { $0.conversationID == chatID }
        #expect(afterBothClosed.contains { !$0.visible }, "closing the last screen did not tell the backend the chat is invisible")
        let typingAfterBothClosed = await backend.typingCallsForTests.filter { $0.conversationID == chatID }
        #expect(typingAfterBothClosed.contains { !$0.typing }, "closing the last screen did not clear typing")
    }

    /// From the tap's own turn until the store has it, in the order of the taps; one the store refuses
    /// goes, and says so.
    @Test func aReactionShowsFromTheTapAndARefusedOneGoes() async throws {
        let backend = PreviewBackend(signedIn: true)
        let model = MessagesServiceModel(service: MessagesService(backend: backend), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let chat = try #require(model.conversations.first?.id)
        await until { !model.messages(in: chat).isEmpty }
        let message = try #require(model.messages(in: chat).last { $0.kind == .message && $0.countdown == nil && !$0.reactions.contains(where: \.isMine) })
        func mine(_ reactions: [ChatReaction]?) -> String? { reactions?.first(where: \.isMine)?.emoji }
        func stored() -> String? { mine(model.messages(in: chat).first { $0.id == message.id }?.reactions) }

        model.toggleReaction("🦖", on: message.id, in: chat)
        #expect(stored() == nil)
        #expect(mine(model.reactionsAhead(in: chat)[message.id]) == "🦖", "not there in the tap's own turn")
        // The same one again before the store answered takes it back; then another.
        model.toggleReaction("🦖", on: message.id, in: chat)
        #expect(model.reactionsAhead(in: chat)[message.id].map { mine($0) == nil } == true)
        model.toggleReaction("🔥", on: message.id, in: chat)
        await until { stored() == "🔥" && model.reactionsAhead(in: chat).isEmpty }
        #expect(stored() == "🔥" && model.reactionsAhead(in: chat).isEmpty, "the last tap stands, and the history alone holds it")

        // Gone from the store before the tap's write.
        await backend.deleteLocally(messageID: MessagesServiceModel.string(message.id), conversationID: MessagesServiceModel.string(chat))
        try #require(stored() == "🔥", "the thread read the deletion already")
        model.toggleReaction("👍", on: message.id, in: chat)
        #expect(mine(model.reactionsAhead(in: chat)[message.id]) == "👍")
        await until { model.failure != nil }
        #expect(model.failure != nil && model.reactionsAhead(in: chat).isEmpty, "the refused one still shows")
    }

    /// Read as the screen reads: each answer names the new message, and every message it does not
    /// name is the same as before. A revision two windows back is not known: the reuse by place
    /// does not add up across windows the caller never saw.
    @Test func aSendNamesOnlyTheRowsItChanged() async throws {
        let backend = PreviewBackend(signedIn: true)
        let service = MessagesService(backend: backend)
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let chat = try #require(model.conversations.first?.id)
        model.setVisible(true, conversation: chat)
        await until { !model.messages(in: chat).isEmpty }
        var rows = model.messages(in: chat)
        var seen = try #require(model.messageChanges(in: chat, since: nil).revision)
        let first = seen
        #expect(model.messageChanges(in: chat, since: seen) == MessageChanges(revision: seen, changed: []), "nothing since its own revision")
        let sent = model.send(text: "Coming", mentions: [], card: nil, replyingTo: nil, in: chat)
        var named = false, windows = 0, known = 0
        await until {
            let now = model.messages(in: chat)
            let changes = model.messageChanges(in: chat, since: seen)
            if let revision = changes.revision, revision != seen {
                windows += 1
                if let changed = changes.changed {
                    known += 1
                    if changed.contains(sent) { named = true }
                    let was = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                    for message in now where !changed.contains(message.id) {
                        #expect(was[message.id] == message, "\(message.text) changed without being named")
                    }
                    #expect(changed.count < now.count, "only what changed, not the history")
                }
                seen = revision
            }
            rows = now
            return named && now.last?.delivery != .sending
        }
        #expect(named, "the new message is named (windows \(windows), known \(known))")
        #expect(known > 0)
        if windows >= 2 {
            #expect(model.messageChanges(in: chat, since: first).changed == nil, "two or more windows back is not known")
        }
        model.setVisible(false, conversation: chat)
    }

    /// A send's bubble, then the store's answer: the second window names what changed since the one
    /// the screen last read, through the one it never saw.
    @Test func windowsTheScreenNeverReadStillNameWhatChanged() throws {
        let ana = MessageItem.Sender(accountID: "a0000000-0000-0000-0000-000000000001", handle: "ana", name: "Ana", isMe: false)
        let me = MessageItem.Sender(accountID: "a0000000-0000-0000-0000-000000000002", handle: "abe", name: "Abe", isMe: true)
        func item(_ text: String, _ sender: MessageItem.Sender, _ delivery: MessageItem.Delivery?, id: String = UUID().uuidString) -> MessageItem {
            MessageItem(
                id: id, conversationID: "c0000000-0000-0000-0000-000000000001", sender: sender, sentAt: Date(timeIntervalSince1970: 1_765_000_000),
                content: .text(text), reactions: [], delivery: delivery
            )
        }
        let read = (0..<6).map { item("line \($0)", $0 % 2 == 0 ? ana : me, nil) }
        let sentID = UUID().uuidString
        // The unread window also changes another message, and the answer a third: all are named.
        var edited = read
        edited[2] = item("line 2, edited", ana, nil, id: read[2].id)
        let bubble = edited + [item("Coming", me, .sending, id: sentID)]
        edited[4] = item("line 4, edited", ana, nil, id: read[4].id)
        let answer = edited + [item("Coming", me, .sent, id: sentID)]
        func derive(_ items: [MessageItem], from last: MessagesThread.Derived?) throws -> MessagesThread.Derived {
            let made = try #require(MessagesServiceModel.derive(items, last: last) as? MessagesServiceModel.Converted)
            return MessagesThread.Derived(items: items, output: made)
        }
        let seen = try derive(read, from: nil)
        let withBubble = try derive(bubble, from: seen)
        let answered = try derive(answer, from: withBubble)
        func window(_ derived: MessagesThread.Derived) throws -> MessagesServiceModel.Converted {
            try #require(derived.output as? MessagesServiceModel.Converted)
        }
        let made = try window(answered)
        let sent = try #require(UUID(uuidString: sentID)), line2 = try #require(UUID(uuidString: read[2].id))
        let line4 = try #require(UUID(uuidString: read[4].id))
        let seenWindow = try window(seen).window, bubbleWindow = try window(withBubble).window
        let unrelated = try window(derive(read, from: nil)).window
        #expect(made.changed(since: seenWindow).map(Set.init) == [sent, line2, line4], "all, named through the window never read")
        #expect(made.changed(since: bubbleWindow).map(Set.init) == [sent, line4], "since the bubble's window: the answer's own changes only")
        #expect(made.changed(since: unrelated) == nil, "a conversion it was not made from is not known")
        var last = answered
        for n in 0..<MessagesServiceModel.Converted.stepsKept {
            last = try derive(answer + [item("more \(n)", ana, nil)], from: last)
        }
        #expect(try window(last).changed(since: seenWindow) == nil)
    }

    /// Its bubble's provisional ring does not keep Countdown off the composer.
    @Test func failedSendsCountdownDoesNotBlockTheComposer() {
        let me = ChatPerson(id: UUID(), name: "Me", handle: "me")
        var failed = ChatMessage(id: UUID(), sender: me, isOwn: true, text: "On in 4 hours", date: Date(), delivery: .failed)
        failed.countdown = ChatCountdown(key: "f", phase: .running, start: Date(), end: Date().addingTimeInterval(14_400), isMine: true)
        #expect(MessagesServiceModel.runningCountdownEnd(in: [failed]) == nil)
        var sent = failed
        sent.delivery = .sent
        #expect(MessagesServiceModel.runningCountdownEnd(in: [sent]) == sent.countdown?.end)
    }

    /// The user's own running one (another phone's, or this device's provisional send) never
    /// blocks: a new one replaces it.
    @Test func countdownStartTracksWhoseRunsCancelAndExpiry() async throws {
        let backend = PreviewBackend(signedIn: true)
        let service = MessagesService(backend: backend)
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        let clock = CountdownClock()
        model.countdownNow = { clock.now }
        model.countdownWait = { await clock.wait($0) }
        defer { clock.end() }
        await until { !model.conversations.isEmpty }
        let chat = try #require(model.conversations.first?.id)
        let chatID = chat.uuidString.lowercased()
        model.setVisible(true, conversation: chat)
        defer { model.setVisible(false, conversation: chat) }
        func blocked() -> Date? {
            if case .othersRunning(let until, _) = model.countdownStart(in: chat) { return until }
            return nil
        }

        #expect(model.countdownStart(in: chat) == .allowed)

        let end = clock.now.addingTimeInterval(60)
        await backend.setRunningCountdownEndForTests(end, in: chatID)
        await until { blocked() != nil }
        #expect(abs((blocked() ?? .distantPast).timeIntervalSince(end)) < 1)

        // Cancelling it allows it again.
        await backend.setRunningCountdownEndForTests(nil, in: chatID)
        await until { model.countdownStart(in: chat) == .allowed }
        #expect(model.countdownStart(in: chat) == .allowed)

        // From another of their phones.
        let shared = clock.now.addingTimeInterval(60)
        await backend.setRunningCountdownEndForTests(shared, in: chatID)
        await until { blocked() != nil }
        await backend.setRunningCountdownEndForTests(shared, mine: true, in: chatID)
        await until { model.countdownStart(in: chat) == .allowed }
        #expect(model.countdownStart(in: chat) == .allowed)
        await backend.setRunningCountdownEndForTests(nil, in: chatID)
        await until { model.countdownStart(in: chat) == .allowed }

        // By its timer, with no new message arriving. The end is the test's clock's; the preview's
        // store keeps the countdown while the real clock has not reached it.
        clock.advance(by: 120)
        let expiry = clock.now.addingTimeInterval(60)
        await backend.setRunningCountdownEndForTests(expiry, in: chatID)
        await until { blocked() != nil }
        #expect(blocked() != nil)
        await until { clock.waits(until: expiry) }
        #expect(clock.waits(until: expiry), "the end timer waits for the countdown's end")
        let woke = MainFlag()
        withObservationTracking {
            _ = model.countdownStart(in: chat)
        } onChange: {
            Task { @MainActor in woke.value = true }
        }
        #expect(blocked() != nil, "still running before its end")
        clock.advance(by: 61)
        await until { woke.value && model.countdownStart(in: chat) == .allowed }
        #expect(woke.value == true)
        #expect(model.countdownStart(in: chat) == .allowed)

        _ = model.send(text: "On in 5", mentions: [], card: nil, replyingTo: nil, countdown: 300, in: chat)
        #expect(model.countdownStart(in: chat) == .allowed)
    }
    /// The list must hear of the help chat's first question, and know of it after a relaunch with
    /// the chat unopened.
    @Test func theOpenListGetsPlainTeamsChatStartedAgainWithItsFirstQuestionAndAfterARelaunch() async throws {
        let anchor = FixedChoices.PlainTeamAnchor(accountID: "04690d1f-e400-47e4-a59d-0fbe29efcd14", accountKey: "k")
        let chatID = "0193f5a2-7c1e-7000-8000-00000000c0de"
        let chat = try #require(UUID(uuidString: chatID))
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-team-row-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        /// Read again on every change it depends on.
        @MainActor final class ListWatch {
            var shown: Bool?
            func watch(_ model: MessagesServiceModel, _ chat: UUID) {
                withObservationTracking {
                    shown = model.conversations.first { $0.id == chat }.map { !$0.hidesFromList }
                } onChange: {
                    Task { @MainActor [weak self, weak model] in
                        guard let self, let model else { return }
                        self.watch(model, chat)
                    }
                }
            }
        }
        func launch() async -> (MessagesService, MessagesServiceModel, ListWatch) {
            let service = MessagesService.preview()
            service.plainTeamAnchor = anchor
            service.teamHelpDirectory = directory
            let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
            await service.debugPreviewPlainTeamChatStartedAgain(conversationID: chatID, accountID: anchor.accountID, accountKey: anchor.accountKey)
            // The account, Plain Team's trust and the welcomes: a later redraw is the question's
            // alone.
            await until {
                service.account.isReady && service.plainTeamTrust == true && !model.teamWelcomes.isEmpty
                    && service.conversations.contains { $0.id == chatID }
            }
            let watch = ListWatch()
            watch.watch(model, chat)
            return (service, model, watch)
        }

        let (service, model, watch) = await launch()
        #expect(watch.shown == false, "empty, it is not listed")
        let team = try #require(model.team(in: chat))
        for _ in 0..<20 { await Task.yield() }
        #expect(watch.shown == false, "opened, nothing asked: still not listed")
        team.ask("how do I change the search engine?")
        await until { watch.shown == true }
        #expect(watch.shown == true, """
            the open list shows the chat with its first question (entries \(team.entries.count), closed \(team.isClosed), \
            asked \(model.teamAsked.contains(chat)), held \(model.teamChats[chat]?.chat === team), trust \(String(describing: service.plainTeamTrust)), \
            read now \(String(describing: model.conversations.first { $0.id == chat }.map { !$0.hidesFromList })))
            """)
        let log = try #require(service.account.account.flatMap { service.teamHelpLogURL(account: $0.id) })
        await until { (try? String(contentsOf: log, encoding: .utf8))?.contains("search engine") == true }

        let (again, relaunchedModel, relaunched) = await launch()
        await until { relaunched.shown == true }
        let held = relaunchedModel.teamChats[chat]?.chat
        #expect(relaunched.shown == true, """
            after a relaunch the list shows it, unopened (held \(held != nil), entries \(held?.entries.count ?? -1), \
            asked \(relaunchedModel.teamAsked.contains(chat)), trust \(String(describing: again.plainTeamTrust)))
            """)
    }

    /// In an open list at once, and after a relaunch with the chat unopened, read once the list is
    /// on screen and never before.
    @Test func plainTeamsRowSaysTheNewestWordsOfItsChatAlsoAfterARelaunch() async throws {
        let anchor = FixedChoices.PlainTeamAnchor(accountID: "04690d1f-e400-47e4-a59d-0fbe29efcd14", accountKey: "k")
        let chatID = "0193f5a2-7c1e-7000-8000-00000000c0df"
        let chat = try #require(UUID(uuidString: chatID))
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-team-latest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hello = Date().addingTimeInterval(-600)
        func launch() async -> (MessagesService, MessagesServiceModel) {
            let service = MessagesService.preview()
            service.plainTeamAnchor = anchor
            service.teamHelpDirectory = directory
            let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
            await service.debugPreviewPlainTeamChat(
                conversationID: chatID, accountID: anchor.accountID, accountKey: anchor.accountKey, welcome: "Hey, this is Plain Team.", date: hello
            )
            await until { service.account.isReady && service.plainTeamTrust == true && service.conversations.contains { $0.id == chatID } }
            return (service, model)
        }
        func row(_ model: MessagesServiceModel) -> ChatSummary? { model.conversations.first { $0.id == chat } }

        let (service, model) = await launch()
        model.listAppears()
        #expect(row(model)?.preview == "Hey, this is Plain Team." && row(model)?.date == hello)
        let team = try #require(model.team(in: chat))
        team.ask("how do I change the search engine?")
        await until { row(model)?.preview.contains("search engine?") == true || team.entries.count > 1 }
        await until { team.latest.map { $0.date == row(model)?.date } == true }
        let shown = try #require(row(model))
        let latest = try #require(team.latest)
        #expect(shown.date > hello && shown.preview.contains(latest.text))
        let log = try #require(service.account.account.flatMap { service.teamHelpLogURL(account: $0.id) })
        await until { (try? String(contentsOf: log, encoding: .utf8))?.contains("search engine") == true }

        let (_, relaunched) = await launch()
        _ = relaunched.conversations
        #expect(relaunched.teamLatestReads.isEmpty, "nothing is read before the list shows")
        relaunched.listAppears()
        await until { (row(relaunched)?.date ?? hello) > hello }
        #expect((row(relaunched)?.date ?? hello) > hello)
        #expect(row(relaunched)?.preview.contains("Plain Team.") == false)
        #expect(relaunched.teamChats[chat] == nil, "the chat is not started for it")

        // Deleted elsewhere while the chat opens (no lease yet).
        #expect(relaunched.team(in: chat)?.entries.isEmpty == true)
        relaunched.closeTeamChats(leases: [])
        #expect(relaunched.teamLatest.isEmpty)
    }

    /// After Start Fresh on a second device: the row shows, with no words and no badge. Not while a
    /// new account waits for its hello, not after a delete, not blocked.
    @Test func plainTeamsEmptyChatHasItsRowAfterStartFresh() async throws {
        let anchor = FixedChoices.PlainTeamAnchor(accountID: "04690d1f-e400-47e4-a59d-0fbe29efcd14", accountKey: "k")
        let chatID = "0193f5a2-7c1e-7000-8000-00000000c0db"
        let chat = try #require(UUID(uuidString: chatID))
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-team-empty-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let made = Date()
        func launch(cleared: Bool = false) async -> (MessagesService, MessagesServiceModel) {
            let service = MessagesService.preview()
            service.plainTeamAnchor = anchor
            service.teamHelpDirectory = directory
            let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
            model.teamEmptyRowNow = { made }
            await service.debugPreviewPlainTeamChatStartedAgain(
                conversationID: chatID, accountID: anchor.accountID, accountKey: anchor.accountKey, date: made, cleared: cleared
            )
            await until { service.account.isReady && service.plainTeamTrust == true && service.conversations.contains { $0.id == chatID } }
            return (service, model)
        }
        func row(_ model: MessagesServiceModel) -> ChatSummary? { model.conversations.first { $0.id == chat } }

        let (service, model) = await launch()
        #expect(row(model)?.hidesFromList == true, "its hello may still come")
        #expect(model.teamEmptyRowWaits[chat] != nil, "the open list is drawn again when it did not")
        // The wait is over whatever the clock says (it may be set back meanwhile).
        model.teamEmptyRowsDue = [chat]
        model.teamEmptyRowNow = { made - 3600 }
        #expect(row(model)?.hidesFromList == false)
        model.teamEmptyRowsDue = []
        model.teamEmptyRowNow = { made + FixedChoices.teamWelcomeWait }
        let shown = try #require(row(model))
        #expect(!shown.hidesFromList && shown.preview.isEmpty && shown.unreadCount == 0 && !shown.isMarkedUnread && shown.date == made)
        #expect(shown.title == "Plain Team" && shown.people.first?.name == "Plain Team", "its profile never came here")
        // No dots for a hello that is not coming; within the wait they show.
        #expect(model.team(in: chat)?.expectsWelcome == false)
        model.closeTeamChats()
        model.teamEmptyRowNow = { made }
        #expect(model.team(in: chat)?.expectsWelcome == true)
        model.closeTeamChats()
        model.teamEmptyRowNow = { made + FixedChoices.teamWelcomeWait }
        await service.debugPreviewPlainTeamChat(
            conversationID: chatID, accountID: anchor.accountID, accountKey: anchor.accountKey, welcome: "Hey, this is Plain Team.", date: made + 20
        )
        await until { row(model)?.preview.isEmpty == false }
        #expect(model.conversations.filter { $0.id == chat && !$0.hidesFromList }.count == 1)

        let (asking, asked) = await launch()
        let team = try #require(asked.team(in: chat))
        team.ask("how do I change the search engine?")
        await until { row(asked)?.hidesFromList == false && row(asked)?.preview.isEmpty == false }
        let log = try #require(asking.account.account.flatMap { asking.teamHelpLogURL(account: $0.id) })
        await until { (try? String(contentsOf: log, encoding: .utf8))?.contains("search engine") == true }
        let (_, relaunched) = await launch()
        relaunched.listAppears()
        await until { row(relaunched)?.hidesFromList == false }
        #expect(row(relaunched)?.preview.isEmpty == false && relaunched.teamChats[chat] == nil)
        try FileManager.default.removeItem(at: log)

        let (_, deleted) = await launch(cleared: true)
        deleted.teamEmptyRowNow = { made + 3600 }
        #expect(row(deleted)?.hidesFromList == true)
        // Blocked: none either.
        let (blocking, blocked) = await launch()
        blocked.teamEmptyRowNow = { made + 3600 }
        #expect(row(blocked)?.hidesFromList == false)
        try await blocking.block(accountID: anchor.accountID)
        await until { row(blocked)?.hidesFromList != false }
        #expect(row(blocked)?.hidesFromList != false)
    }

    /// An answer from the help log has its item for the menu, the person's question has none, and
    /// safety's list holds the answer with no message in the chat.
    @Test func plainTeamsAnswersReachReport() async throws {
        let anchor = FixedChoices.PlainTeamAnchor(accountID: "04690d1f-e400-47e4-a59d-0fbe29efcd14", accountKey: "k")
        let chatID = "0193f5a2-7c1e-7000-8000-00000000c0da"
        let chat = try #require(UUID(uuidString: chatID))
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-team-report-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = MessagesService.preview()
        service.plainTeamAnchor = anchor
        service.teamHelpDirectory = directory
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await service.debugPreviewPlainTeamChatStartedAgain(conversationID: chatID, accountID: anchor.accountID, accountKey: anchor.accountKey)
        await until { service.account.isReady && service.plainTeamTrust == true && service.conversations.contains { $0.id == chatID } }
        #expect(await service.teamAnswers(in: chatID).isEmpty)
        let team = try #require(model.team(in: chat))
        team.ask("someone said they will hurt me")
        await until { team.entries.contains { $0.role == .assistant } }
        let question = try #require(team.entries.first { $0.role == .me }), answer = try #require(team.entries.first { $0.role == .assistant })
        #expect(model.reportItem(question.id, in: chat) == nil)
        let item = try #require(model.reportItem(answer.id, in: chat))
        #expect(item.text == answer.text && item.sender.accountID == anchor.accountID && !item.sender.isMe)
        #expect(await service.teamAnswers(in: chatID).map(\.id) == [item.id])
        #expect(await service.teamAnswers(in: "00000000-0000-7000-8000-000000000023").isEmpty, "no other chat's")

        // Once the chat is deleted, a sheet still open sends nothing of it.
        let listed = await service.teamAnswers(in: chatID)
        func send() async throws -> Bool {
            try await service.report(
                conversationID: chatID, category: 5, note: "", reportedAccountIDs: [anchor.accountID], chosenMessageIDs: [item.id], contextMessageIDs: [],
                answers: listed
            )
        }
        #expect(try await send())
        let log = try #require(service.account.account.flatMap { service.teamHelpLogURL(account: $0.id) })
        model.closeTeamChats()
        await service.teamLog.erase(log)
        await #expect(throws: MessagesError.notFound) { _ = try await send() }
    }

    /// As a delete here does: nothing it holds is shown or written back to its log.
    @Test func aDeleteOnAnotherPhoneEndsTheHeldHelpChat() async throws {
        let service = MessagesService.preview()
        let model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        let log = FileManager.default.temporaryDirectory.appending(path: "plain-adapter-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: log) }
        let chat = TeamChat(
            conversation: UUID(), transport: StubTeamTransport(), facts: TeamDeviceFacts(version: "1.0", build: 1, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: log, helpData: { nil }
        )
        model.teamChats[chat.conversation] = ("account", chat)
        let cleared = try #require(service.onTeamChatCleared)
        cleared(nil)
        #expect(model.teamChats.isEmpty)
        #expect(chat.isClosed)
    }

    /// The chat screen asks with its `ChatMessage`'s own ids. In the preview's group "Saturday
    /// hike", "Count me in" has 👍 from the user and Ana, ❤️ from Dario; the user comes first.
    @Test func whoReactedNamesEveryoneOnTheServicesPath() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        let chat = try #require(UUID(uuidString: "00000000-0000-7000-8000-000000000023"))
        await until { model.conversations.contains { $0.id == chat } }
        model.setVisible(true, conversation: chat)
        defer { model.setVisible(false, conversation: chat) }
        await until { model.messages(in: chat).contains { $0.text == "Count me in" } }
        let message = try #require(model.messages(in: chat).first { $0.text == "Count me in" })
        let found = await model.reactors(of: message, in: chat)
        #expect(found.map(\.emoji) == ["👍", "❤️"])
        #expect(found.map { $0.people.map(\.name) } == [["Ana"], ["Dario"]])
        let card = ChatReactors(found, me: model.me, countdown: false)
        #expect(card.rows.map(\.isMine) == [true, false, false])
        #expect(card.filters)
    }
}

@MainActor
private final class StubTeamTransport: TeamChatTransport {
    var onAnswer: (@MainActor (TeamAnswer) -> Void)?
    func isTrusted() async -> Bool { false }
    func assistOffer() async -> TeamAssistOffer? { nil }
    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String { "" }
    func states(_ ids: [String]) async -> [String: TeamSendState] { [:] }
}
#endif
