#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import MessagesCore
import Testing
import UIKit

/// The countdown's bubble and words (docs/research/chat-timer-plan.md §4.1, §14 A1 to A5, T4, T21,
/// T22, P14).
@MainActor
struct CountdownViewTests {
    let ana = ChatPerson(id: UUID(), name: "Ana Reyes", handle: "ana")
    let leo = ChatPerson(id: UUID(), name: "Leo Park", handle: "leo")

    func countdown(start: Date = Date(), seconds: TimeInterval = 600, phase: ChatCountdown.Phase = .running, answers: [ChatCountdown.Answer] = [],
                   mine: Bool = false) -> ChatCountdown {
        ChatCountdown(key: "k", phase: phase, start: start, end: start.addingTimeInterval(seconds), answers: answers, isMine: mine)
    }

    /// A1: minutes, rounded up; less than a minute; now; ended; cancelled.
    @Test func voiceOverLabel() {
        let now = Date()
        let c = countdown(start: now, seconds: 1080)
        #expect(CountdownWording.spoken(c, at: now) == "Countdown, 18 minutes left")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1080 - 61)) == "Countdown, 2 minutes left")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1080 - 30)) == "Countdown, less than a minute left")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1081)) == "Countdown, now")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1080 + 16 * 60)) == "Countdown ended")
        #expect(CountdownWording.spoken(countdown(phase: .cancelled), at: now) == "Countdown cancelled")
    }

    /// The answers row to VoiceOver, In first.
    @Test func answersSpoken() {
        let c = countdown(answers: [.init(person: ana, answer: .going), .init(person: leo, answer: .late)])
        #expect(CountdownWording.answersSpoken(c) == "Ana Reyes in, Leo Park late")
    }

    /// The time on the bubble: m:ss, h:mm:ss above an hour.
    @Test func clock() {
        #expect(CountdownWording.clock(1122) == "18:42")
        #expect(CountdownWording.clock(3900) == "1:05:00")
        #expect(CountdownWording.clock(0.2) == "0:01")
        #expect(CountdownWording.duration(300) == "5 min")
        #expect(CountdownWording.duration(3600) == "1 hour")
        #expect(CountdownWording.emptyText(1200) == "On in 20 min")
    }

    /// T4: the record's time follows the zone shown, from the same instant.
    @Test func endedTimeFollowsZone() {
        let c = countdown(start: Date(timeIntervalSince1970: 1_796_850_000), seconds: 600, phase: .ended, answers: [.init(person: ana, answer: .going)])
        #expect(CountdownWording.record(c).hasPrefix("Ended "))
        #expect(CountdownWording.record(c).hasSuffix("Ana Reyes in"))
    }

    /// The ring: the share gone; Reduce Motion steps by the minute (A3).
    @Test func reduceMotionSteps() {
        let start = Date()
        let c = countdown(start: start, seconds: 600)
        #expect(abs(c.progress(at: start.addingTimeInterval(150)) - 0.25) < 0.001)
        #expect(abs(CountdownRingView.minuteStep(c, now: start.addingTimeInterval(150)) - 0.2) < 0.001)
    }

    #if DEBUG
    /// The ring fills for minutes: never above a clock's rate, so the screen can rest.
    @Test func theRingFillsAtAClocksRate() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let ring = CountdownRingView(frame: CGRect(x: 0, y: 0, width: 22, height: 22))
        window.addSubview(ring)
        window.isHidden = false
        defer { window.isHidden = true }
        ring.show(countdown(start: Date(), seconds: 600), now: Date(), reduceMotion: false)
        let rate = try #require(ring.fillingRate)
        #expect(rate.maximum <= 15)
    }
    #endif

    /// Zero: "Now" until settle, then the record (§4.1).
    @Test func zeroCardState() {
        let start = Date().addingTimeInterval(-700)
        let c = countdown(start: start, seconds: 600)
        #expect(!c.isRunning(at: Date()))
        #expect(c.isNow(at: Date()))
        #expect(!c.isNow(at: start.addingTimeInterval(600 + Double(FixedChoices.messagesCountdownSettle) + 1)))
    }

    /// The line inside the bubble keeps one width while it counts (no re-layout per tick), and
    /// the capsules sit on the message's side; at a large size they wrap (A4).
    @Test func lineAndCapsules() {
        let fonts = ChatFonts(category: .large)
        let c = countdown()
        let a = ChatMeasurer.countdownLine(c, fonts: fonts, maxWidth: 260)
        let b = ChatMeasurer.countdownLine(c, fonts: fonts, maxWidth: 260, now: Date().addingTimeInterval(590))
        #expect(a.size == b.size)
        #expect(a.record == nil)
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        let bubble = CGRect(x: 16, y: 0, width: 200, height: 60)
        _ = ChatMeasurer.answersRow(c, into: &layout, below: bubble, y: 60, own: false, fonts: fonts, width: 402, margin: 16)
        #expect(layout.answerCapsules.map(\.answer) == [.going, .late, .out])
        #expect(layout.answerCapsules.first?.frame.minX == bubble.minX)
        var big = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(c, into: &big, below: bubble, y: 60, own: false, fonts: ChatFonts(category: .accessibilityExtraExtraExtraLarge), width: 200, margin: 16)
        let ys = Set(big.answerCapsules.map(\.frame.minY))
        #expect(ys.count == 3, "they wrap under each other")
        // In a column the three take one width, the widest's, and line up at the start.
        #expect(Set(big.answerCapsules.map(\.frame.width)).count == 1)
        #expect(Set(big.answerCapsules.map(\.frame.minX)).count == 1)
        #expect(big.answerColumn && !layout.answerColumn)
    }

    /// Once answered, no row under the bubble: the answer is the message's reaction.
    @Test func answeredShowsNoRow() {
        let people = (0..<7).map { ChatCountdown.Answer(person: ChatPerson(id: UUID(), name: "P\($0)", handle: "p\($0)"), answer: .going) }
        var c = countdown(answers: people)
        c.myAnswer = .going
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        let y = ChatMeasurer.answersRow(c, into: &layout, below: CGRect(x: 16, y: 0, width: 200, height: 60), y: 60, own: false, fonts: ChatFonts(category: .large), width: 402, margin: 16)
        #expect(y == 60)
        #expect(layout.answers == nil && layout.answerCapsules.isEmpty)
    }

    /// countdown-answers-clear (owner, 2026-12-16): each button says its whole answer after the
    /// emoji it becomes ("👍 I'm in"), at the text size; at least 38 pt tall; wide enough for both.
    @Test func buttonsCarryEmojiAndWords() {
        #expect(CountdownAnswer.allCases.map(CountdownWording.capsule) == ["I'm in", "Late", "Can't"])
        #expect(CountdownAnswer.allCases.map(CountdownWording.emoji) == ["👍", "⏳", "👎"])
        let fonts = ChatFonts(category: .large)
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(countdown(), into: &layout, below: CGRect(x: 16, y: 0, width: 200, height: 60), y: 60, own: false, fonts: fonts, width: 402, margin: 16)
        for (answer, frame) in layout.answerCapsules {
            #expect(frame.height >= ChatRowLayout.capsuleHeight)
            let word = ("\(CountdownWording.emoji(answer)) \(CountdownWording.capsule(answer))" as NSString).size(withAttributes: fonts.answerAttrs).width
            #expect(frame.width >= word + 2 * ChatRowLayout.capsuleInset - 1, "\(answer): room for the emoji and the word")
        }
        #expect(layout.answerIntro == nil, "no line unless it is the first time")
    }

    /// The one-time line: over the buttons, on the message's side, with the sender's first name;
    /// the buttons move down under it; VoiceOver's group names whose countdown it is.
    @Test func introLineOverTheButtons() {
        let fonts = ChatFonts(category: .large)
        let bubble = CGRect(x: 16, y: 0, width: 200, height: 60)
        var plain = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(countdown(), into: &plain, below: bubble, y: 60, own: false, fonts: fonts, width: 402, margin: 16, sender: "Ana Reyes")
        var c = countdown()
        c.intro = true
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        let y = ChatMeasurer.answersRow(c, into: &layout, below: bubble, y: 60, own: false, fonts: fonts, width: 402, margin: 16, sender: "Ana Reyes")
        #expect(layout.answerIntroText == "Ana started a countdown. Tap one to answer.")
        let line = try! #require(layout.answerIntro)
        #expect(line.minX == bubble.minX)
        #expect(line.maxY <= (layout.answerCapsules.first?.frame.minY ?? 0))
        #expect(y > (plain.answerCapsules.first?.frame.maxY ?? 0), "the row grows by the line")
        #expect(layout.answers?.minY == line.minY, "the answers' group holds the line")
        #expect(CountdownWording.answersGroup(sender: "Ana Reyes") == "Answer to Ana's countdown")
        #expect(CountdownWording.intro(sender: "") == "A countdown started. Tap one to answer.")
        // Narrow and large: the line wraps, it never runs past the room.
        var narrow = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(
            c, into: &narrow, below: bubble, y: 60, own: false, fonts: ChatFonts(category: .accessibilityExtraExtraExtraLarge), width: 260, margin: 16,
            sender: "Maximiliano Fernández-Okafor"
        )
        let wrapped = try! #require(narrow.answerIntro)
        #expect(wrapped.maxX <= 260 - 16 + 0.5)
        #expect(wrapped.height > ceil(ChatFonts(category: .accessibilityExtraExtraExtraLarge).answerIntro.lineHeight))
        // Answered: neither the line nor the buttons.
        c.myAnswer = .late
        var answered = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(c, into: &answered, below: bubble, y: 60, own: false, fonts: fonts, width: 402, margin: 16, sender: "Ana Reyes")
        #expect(answered.answerIntro == nil && answered.answerCapsules.isEmpty)
    }

    /// Which countdown carries the line: someone else's, running, not answered, not hidden.
    @Test func introOnlyOnAnAnswerableCountdown() {
        let now = Date()
        func message(_ c: ChatCountdown?) -> ChatMessage {
            var m = ChatMessage(id: UUID(), sender: ana, isOwn: c?.isMine ?? false, text: "Squads in 10", date: now)
            m.countdown = c
            return m
        }
        #expect(ConversationViewController.introEligible(message(countdown(start: now)), now: now))
        #expect(!ConversationViewController.introEligible(message(countdown(start: now, mine: true)), now: now))
        #expect(!ConversationViewController.introEligible(message(countdown(start: now, phase: .cancelled)), now: now))
        #expect(!ConversationViewController.introEligible(message(countdown(start: now.addingTimeInterval(-700))), now: now), "ended")
        var answered = countdown(start: now)
        answered.myAnswer = .going
        #expect(!ConversationViewController.introEligible(message(answered), now: now))
        let shown = [message(countdown(start: now)), message(nil)]
        let marked = ConversationViewController.withCountdownIntro(shown, on: shown[0].id)
        #expect(marked[0].countdown?.intro == true)
        #expect(ConversationViewController.withCountdownIntro(shown, on: nil)[0].countdown?.intro == false)
    }

    /// At the largest text a pill of many reactions never runs past the column: it wraps inside
    /// it and grows taller (Codex on answers-as-reactions, 2026-12-16).
    @Test func aWideReactionPillWrapsInTheColumn() throws {
        let emoji = ["👍", "⏳", "👎", "❤️", "😂", "🔥", "🎉", "😮", "🙏", "👀"]
        let message = ChatMessage(
            id: UUID(), sender: ana, isOwn: false, text: "Squads in 10", date: Date(),
            reactions: emoji.map { ChatReaction(emoji: $0, count: 12, isMine: false) }
        )
        let fonts = ChatFonts(category: .accessibilityExtraExtraExtraLarge)
        let width: CGFloat = 375
        let rows = ChatMeasurer.measure(ChatTimeline(messages: [message], isGroup: true, now: Date()).rows, width: width, isGroup: true, fonts: fonts)
        let pill = try #require(rows.compactMap(\.reactions).first)
        // In the incoming column: past the sender's face in a group, never past the screen.
        #expect(pill.minX >= ChatMetrics.margin + ChatMetrics.smallAvatar + ChatMetrics.avatarGap - 0.5)
        #expect(pill.maxX <= width - ChatMetrics.margin + 0.5)
        #expect(pill.height > ceil(fonts.reaction.lineHeight) + 8, "it wraps onto more lines")
    }

    /// The sender never gets capsules.
    @Test func senderHasNoCapsules() {
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(countdown(mine: true), into: &layout, below: .zero, y: 0, own: true, fonts: ChatFonts(category: .large), width: 402, margin: 16)
        #expect(layout.answerCapsules.isEmpty)
    }

    /// T21, T22, G10: quotes, Copy and Share carry the words without the compatibility line (the
    /// engine strips it before the text reaches the screen).
    @Test func copyDropsLine() {
        let (suffix, units) = CountdownBody.line("10 min")
        #expect(CountdownBody.display("I'm on" + suffix, line: units) == "I'm on")
    }

    /// Opening a conversation while the Messages surface is hidden (`!isShown`, off-window) must
    /// not load the conversation view or read its messages via countdown setup.
    @Test func hiddenOpenMakesNoCountdownMessageRead() {
        let model = CountingCountdownModel(.countdown)
        for conversation in [MessagesFixtureModel.Conversation.ana, MessagesFixtureModel.Conversation.gameNight] {
            let surface = MessagesViewController(model: model, style: .fullScreen)
            surface.isShown = false
            surface.open(conversation, animated: false)
            #expect(surface.openConversation == conversation)
            #expect(model.messagesReadCounts[conversation, default: 0] == 0)
            surface.isShown = true
            surface.isShown = false
            #expect(model.messagesReadCounts[conversation, default: 0] == 0)
        }
    }

    /// The countdown ticker stays unloaded/stopped while hidden, starts lazily once the
    /// conversation is shown in a window, and toggles without re-reading `messages(in:)`.
    @Test func countdownTickerStartsWhenShownWithoutExtraReads() {
        let model = CountingCountdownModel(.countdown)
        let conversation = MessagesFixtureModel.Conversation.gameNight
        let host = CountdownTestHost()
        let controller = ConversationViewController(conversation: conversation, model: model, host: host)

        controller.isSurfaceShown = false
        controller.updateCountdownTicker()
        #expect(!controller.isViewLoaded)
        #expect(controller.countdownTicker == nil)
        #expect(model.messagesReadCounts[conversation, default: 0] == 0)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            controller.isSurfaceShown = false
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        #expect(controller.countdownTicker == nil)
        let readsBeforeShow = model.messagesReadCounts[conversation, default: 0]

        controller.isSurfaceShown = true
        #expect(controller.countdownTicker != nil)
        #expect(model.messagesReadCounts[conversation, default: 0] == readsBeforeShow)

        controller.isSurfaceShown = false
        #expect(controller.countdownTicker == nil)
        #expect(model.messagesReadCounts[conversation, default: 0] == readsBeforeShow)

        controller.isSurfaceShown = true
        #expect(controller.countdownTicker != nil)
        #expect(model.messagesReadCounts[conversation, default: 0] == readsBeforeShow)

        controller.viewDidDisappear(false)
        #expect(controller.countdownTicker == nil)
        #expect(model.messagesReadCounts[conversation, default: 0] == readsBeforeShow)
    }

    /// A link to a message that is not in the chat (gone, or past the window's cap) ends its
    /// search when a page brings nothing, instead of reading forever on the main actor (Codex
    /// review, countdown-activity-v2 r1). Fails on the old code: `finally` never runs.
    @Test(.timeLimit(.minutes(1))) func revealOfMissingMessageStopsWhenPagingStalls() async {
        let model = CountingCountdownModel(.countdown)
        let conversation = MessagesFixtureModel.Conversation.gameNight
        let host = CountdownTestHost()
        let controller = ConversationViewController(conversation: conversation, model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            controller.isSurfaceShown = false
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        controller.isSurfaceShown = true
        await waitUntil("the first rows", on: controller) { !model.messages(in: conversation).isEmpty }
        model.earlierStuck = true
        var ended = false
        controller.reveal(fromGallery: UUID(), flash: false, announceIfGone: false, finally: { ended = true })
        await waitUntil("the search ends", on: controller) { ended }
        #expect(ended)
        #expect(model.earlierLoads <= 2)
    }

    /// Owner, 2026-12-15: "you should be able to replace your own countdowns but not others in a
    /// group chat". The user's own running countdown leaves Countdown offered (a new one replaces
    /// it); cancelling it changes nothing there.
    @Test(.timeLimit(.minutes(1))) func composerKeepsCountdownWhileTheUsersOwnRuns() async {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        let conversation = MessagesFixtureModel.Conversation.ana
        let host = CountdownTestHost()
        let controller = ConversationViewController(conversation: conversation, model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            controller.isSurfaceShown = false
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        controller.isSurfaceShown = true

        #expect(model.countdownStart(in: conversation) == .allowed)
        #expect(controller.composer.countdownStart == .allowed)

        let id = model.send(text: "On in 10", mentions: [], card: nil, replyingTo: nil, countdown: 600, in: conversation)
        #expect(model.countdownStart(in: conversation) == .allowed)
        #expect(controller.composer.countdownStart == .allowed)
        #expect(controller.composer.countdownBlockedLine(at: Date()) == nil)

        model.changeCountdown(.cancel, on: id, in: conversation)
        #expect(model.countdownStart(in: conversation) == .allowed)
    }

    /// Owner, 2026-12-15: someone else's running countdown (Ana's in Game night) dims Countdown:
    /// + › Countdown is one dimmed row whose second line says whose and the time left, and Hold
    /// Send's presets are dimmed under the same line. Read at the menu's open.
    @Test(.timeLimit(.minutes(1))) func composerDimsCountdownWhileSomeoneElsesRuns() async {
        let model = MessagesFixtureModel(.countdown)
        let conversation = MessagesFixtureModel.Conversation.gameNight
        let host = CountdownTestHost()
        let controller = ConversationViewController(conversation: conversation, model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            controller.isSurfaceShown = false
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        controller.isSurfaceShown = true

        guard case .othersRunning(let until, let name) = model.countdownStart(in: conversation) else {
            Issue.record("Ana's running countdown does not dim Countdown: \(model.countdownStart(in: conversation))")
            return
        }
        #expect(name == "Ana Reyes")
        await waitUntil("composer dims countdown options", on: controller) {
            controller.composer.countdownStart != .allowed && controller.composer.countdownStart != .unavailable
        }
        let at = until.addingTimeInterval(-(18 * 60 + 32))
        let line = controller.composer.countdownBlockedLine(at: at)
        #expect(line == "Ana · 18:32 left")

        let plus = controller.composer.plusCountdownElement(at: at)
        let row = try? #require(plus as? UIAction)
        #expect(row?.title == "Countdown")
        #expect(row?.subtitle == "Ana · 18:32 left")
        #expect(row?.attributes.contains(.disabled) == true)

        let hold = controller.composer.holdSendElements(at: at)
        let section = try? #require(hold.first as? UIMenu)
        #expect(hold.count == 1)
        #expect(section?.title == "Ana · 18:32 left")
        #expect(section?.options.contains(.displayInline) == true)
        let presets = (section?.children ?? []).compactMap { $0 as? UIAction }
        #expect(presets.count == FixedChoices.messagesCountdownPresets.count)
        #expect(presets.allSatisfy { $0.attributes.contains(.disabled) })
    }

    /// The dimmed line: the first name and the time left; the time alone without a name.
    @Test func othersRunningWording() {
        #expect(CountdownWording.othersRunning(name: "Ana Reyes", remaining: 18 * 60 + 32) == "Ana · 18:32 left")
        #expect(CountdownWording.othersRunning(name: "", remaining: 65 * 60) == "1:05:00 left")
    }

    private func waitUntil(
        _ what: String,
        on controller: ConversationViewController,
        timeout: TimeInterval = 30,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        if condition() { return }
        let waiter = CountdownComposerWaiter(what: what, controller: controller, condition: condition)
        await withCheckedContinuation { continuation in
            waiter.start(continuation: continuation, timeout: timeout)
        }
        withExtendedLifetime(waiter) {}
    }
}

@MainActor
private final class CountdownComposerWaiter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var timer: Timer?
    private let controller: ConversationViewController
    private let what: String
    private let condition: @MainActor () -> Bool
    private let previousShown: ((ConversationViewController) -> Void)?
    private let previousSettled: (() -> Void)?

    init(
        what: String,
        controller: ConversationViewController,
        condition: @escaping @MainActor () -> Bool
    ) {
        self.what = what
        self.controller = controller
        self.condition = condition
        self.previousShown = controller.onRowsShownForTests
        self.previousSettled = controller.onMeasureSettledForTests
    }

    func start(continuation: CheckedContinuation<Void, Never>, timeout: TimeInterval) {
        self.continuation = continuation
        controller.onRowsShownForTests = { [weak self] vc in
            self?.previousShown?(vc)
            self?.check()
        }
        controller.onMeasureSettledForTests = { [weak self] in
            self?.previousSettled?()
            self?.check()
        }
        // Deadline guard against a hang (docs/testing.md: 30 s for Plain's own pipelines).
        let deadline = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timedOut()
            }
        }
        RunLoop.main.add(deadline, forMode: .common)
        timer = deadline
        Task { @MainActor [weak self] in
            self?.check()
        }
    }

    func check() {
        if condition() {
            finish(timedOut: false)
        }
    }

    private func timedOut() {
        finish(timedOut: !condition())
    }

    private func finish(timedOut: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.invalidate()
        timer = nil
        controller.onRowsShownForTests = previousShown
        controller.onMeasureSettledForTests = previousSettled
        if timedOut {
            Issue.record("timed out waiting for \(what)")
        }
        continuation.resume()
    }
}

@MainActor
private final class CountdownTestHost: ConversationHost {
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {}
    func conversation(_ conversation: ConversationViewController, openLink url: URL) {}
    func conversationShowInfo(_ conversation: ConversationViewController) {}
    func conversationGoBack(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, say text: String) {}
    func conversationDidDeliverSend(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] { [] }
    var conversationCanCheckCode: Bool { false }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) {}
}

@MainActor
private final class CountingCountdownModel: MessagesUIModel {
    private let base: MessagesFixtureModel
    private(set) var messagesReadCounts: [UUID: Int] = [:]

    init(_ scenario: MessagesFixtureModel.Scenario) {
        base = MessagesFixtureModel(scenario)
    }

    var me: ChatPerson { base.me }
    var conversations: [ChatSummary] { base.conversations }
    var friends: [ChatPerson] { base.friends }
    var requested: [ChatPerson] { base.requested }
    var requestCount: Int { base.requestCount }
    var connection: ChatConnection { base.connection }
    var setup: ChatSetup? { base.setup }
    var joinAvailable: Bool { base.joinAvailable }
    var pendingJoinIsPad: Bool? { base.pendingJoinIsPad }
    var setupProblemIsOffline: Bool? { base.setupProblemIsOffline }
    func refreshJoins() { base.refreshJoins() }
    var capabilities: ChatCapabilities { base.capabilities }
    var failure: ChatFailure? { base.failure }
    func clearFailure() { base.clearFailure() }
    func setVisible(_ visible: Bool, conversation: UUID, screen: UUID) { base.setVisible(visible, conversation: conversation, screen: screen) }
    /// The window at its cap while the store still has more: `hasEarlier` stays true and a load
    /// brings nothing (the real model stops at `capacity`).
    var earlierStuck = false
    private(set) var earlierLoads = 0
    func hasEarlier(in conversation: UUID) -> Bool { earlierStuck || base.hasEarlier(in: conversation) }
    func loadEarlier(in conversation: UUID) async {
        earlierLoads += 1
        if earlierStuck { return }
        await base.loadEarlier(in: conversation)
    }
    func dropEarlier(in conversation: UUID, screen: UUID) { base.dropEarlier(in: conversation, screen: screen) }
    func setLease(in conversation: UUID, screen: UUID, anchors: [UUID]) {
        base.setLease(in: conversation, screen: screen, anchors: anchors)
    }
    func endLease(in conversation: UUID, screen: UUID) { base.endLease(in: conversation, screen: screen) }

    func messages(in conversation: UUID) -> [ChatMessage] {
        messagesReadCounts[conversation, default: 0] += 1
        return base.messages(in: conversation)
    }

    func members(of conversation: UUID) -> [ChatMember] { base.members(of: conversation) }
    func draft(in conversation: UUID) -> String { base.draft(in: conversation) }
    func draftMentions(in conversation: UUID) -> [ChatComposerMention] { base.draftMentions(in: conversation) }
    func setDraft(_ text: String, mentions: [ChatComposerMention], in conversation: UUID) {
        base.setDraft(text, mentions: mentions, in: conversation)
    }
    func setTyping(_ typing: Bool, in conversation: UUID) { base.setTyping(typing, in: conversation) }
    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID {
        base.send(text: text, mentions: mentions, card: card, replyingTo: replyingTo, in: conversation)
    }
    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, countdown: Int, in conversation: UUID) -> UUID {
        base.send(text: text, mentions: mentions, card: card, replyingTo: replyingTo, countdown: countdown, in: conversation)
    }
    func countdownStart(in conversation: UUID) -> CountdownStart { base.countdownStart(in: conversation) }
    func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID) {
        base.answerCountdown(answer, on: message, in: conversation)
    }
    func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID) {
        base.changeCountdown(change, on: message, in: conversation)
    }
    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID] {
        base.send(text: text, mentions: mentions, attachments: attachments, replyingTo: replyingTo, in: conversation)
    }
    func transfer(of message: UUID) -> Double? { base.transfer(of: message) }
    func load(_ message: UUID, item index: Int, in conversation: UUID) { base.load(message, item: index, in: conversation) }
    func retry(_ message: UUID, in conversation: UUID) { base.retry(message, in: conversation) }
    func discard(_ message: UUID, in conversation: UUID) { base.discard(message, in: conversation) }
    func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID) {
        base.toggleReaction(emoji, on: message, in: conversation)
    }
    func edit(_ message: UUID, text: String, mentions: [ChatComposerMention], in conversation: UUID) async -> Bool {
        await base.edit(message, text: text, mentions: mentions, in: conversation)
    }
    func unsend(_ message: UUID, in conversation: UUID) { base.unsend(message, in: conversation) }
    func deleteForMe(_ message: UUID, in conversation: UUID, as account: UUID) async -> Bool { await base.deleteForMe(message, in: conversation, as: account) }
    func markRead(_ conversation: UUID) { base.markRead(conversation) }
    func markUnread(_ conversation: UUID) { base.markUnread(conversation) }
    func setMute(_ mute: ChatMute?, for conversation: UUID) { base.setMute(mute, for: conversation) }
    func setPinned(_ pinned: Bool, for conversation: UUID) { base.setPinned(pinned, for: conversation) }
    func setHidesMedia(_ on: Bool, for conversation: UUID) { base.setHidesMedia(on, for: conversation) }
    func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID) {
        base.setHidden(hidden, message: message, in: conversation)
    }
    func delete(_ conversation: UUID) { base.delete(conversation) }
    func startConversation(with people: [UUID], name: String?) async -> UUID? {
        await base.startConversation(with: people, name: name)
    }
    func rename(_ conversation: UUID, to name: String) { base.rename(conversation, to: name) }
    func setPhoto(_ jpeg: Data?, for conversation: UUID) async -> GroupPhotoResult {
        await base.setPhoto(jpeg, for: conversation)
    }
    func add(_ people: [UUID], to conversation: UUID) { base.add(people, to: conversation) }
    func remove(_ person: UUID, from conversation: UUID) { base.remove(person, from: conversation) }
    func leave(_ conversation: UUID) { base.leave(conversation) }
    func acceptKeyChange(of person: UUID, change: ChatKeyChange, in conversation: UUID) {
        base.acceptKeyChange(of: person, change: change, in: conversation)
    }
    func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard? {
        await base.card(for: url, textReady: textReady)
    }
}
#endif
