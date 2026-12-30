#if canImport(UIKit)
import BrowserCore
import Foundation
import Messages
import MessagesCore
@testable import ShellUI
import Testing
import UIKit

/// The pending route, on a scripted account, catch-up, store and window. The app's background
/// notification goes to the whole process: some tests here post it, and one posted by another suite
/// ends a route under test here, so all take their turn (`OwnMotion`).
@MainActor @Suite(.serialized, .ownMotion) struct CommentMentionRouteTests {
    static let account = "00000000-0000-7000-8000-00000000000a"
    static let host = "nytimes.com"
    static let comment = UUID(uuidString: "00000000-0000-7000-8000-0000000000cc")!
    static let page = URL(string: "https://www.nytimes.com/2026/12/10/climate/story.html")!

    @MainActor final class Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// The tasks a test holds back (`within`'s `start`).
    @MainActor final class Held {
        var tasks: [Task<Void, Never>] = []
    }

    @MainActor final class Window: CommentMentionWindow {
        /// Runs what waits for it in that turn, as the app's window does.
        var isReadyForCommentMention = false {
            didSet {
                guard isReadyForCommentMention, !oldValue else { return }
                let waiting = readyWaiters
                readyWaiters = []
                for body in waiting { body() }
            }
        }
        private var readyWaiters: [@MainActor () -> Void] = []

        func whenReadyForCommentMention(_ body: @escaping @MainActor () -> Void) {
            if isReadyForCommentMention { return body() }
            readyWaiters.append(body)
        }

        var mark = "tab 1"
        private(set) var marksRead = 0
        var commentMentionMark: AnyHashable {
            marksRead += 1
            return mark
        }
        /// A tap, a key, Back, a link they followed.
        var actions = 0
        var commentMentionActions: Int { actions }
        /// Captures tap-time tickets for the pane gate.
        var paneGate = IntentGate()
        func sidePaneTicket() -> IntentGate.Ticket { paneGate.ticket() }
        var opened: [CommentMentionTarget] = []
        var openedCauses: [PaneCause] = []
        var checks: [Bool] = []
        /// The opening turn waits, as for a sheet giving way, until `runDeferred`.
        var defers = false
        private(set) var deferred: [@MainActor () -> Void] = []

        func openCommentMention(
            _ target: CommentMentionTarget, check: @escaping @MainActor () -> Bool, otherwise: @escaping @MainActor () -> Void,
            signpost: CommentMentionSignpost, cause: PaneCause
        ) {
            openedCauses.append(cause)
            let turn: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                let valid = check()
                checks.append(valid)
                guard valid else { return otherwise() }
                opened.append(target)
                signpost.end("found")
            }
            if defers { deferred.append(turn) } else { turn() }
        }

        func runDeferred() {
            let turns = deferred
            deferred = []
            for turn in turns { turn() }
        }

        /// What the check said; where it went (nil: Messages) goes to `onChat`.
        var chatChecks: [Bool] = []
        var chatCauses: [PaneCause] = []
        var onChat: (@MainActor (String?) -> Void)?
        /// As `defers`, for the chat path, until `runDeferredChats`.
        var defersChat = false
        private(set) var deferredChats: [@MainActor () -> Void] = []

        func openCommentMentionChat(conversationID: String?, check: @escaping @MainActor () -> Bool, cause: PaneCause) {
            chatCauses.append(cause)
            let turn: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                let valid = check()
                chatChecks.append(valid)
                if valid { onChat?(conversationID) }
            }
            if defersChat { deferredChats.append(turn) } else { turn() }
        }

        func runDeferredChats() {
            let turns = deferredChats
            deferredChats = []
            for turn in turns { turn() }
        }
    }

    @MainActor final class Script {
        var account: CommentMentionRoute.Environment.Account = .ready(CommentMentionRouteTests.account)
        /// Nil holds it at `gate`.
        var caughtUp: Bool? = true
        let gate = Gate()
        var heldAnswer = false
        /// Set before `environment()`: the catch-up's wait runs out only once this opens.
        var deadline: Gate?
        /// The card is stored only once a catch-up ran (a tap before the message arrived).
        var storedAfterCatchUp = false
        var stored = true
        var valid = true
        /// Such as an unsend or a delete.
        var changes = 0
        var window: Window? = Window() {
            didSet { wire() }
        }
        var requestedSceneIDs: [String?] = []
        /// Nil falls back to `window`.
        var windowForScene: ((String?) -> Window?)?
        /// Nil falls back to `window`.
        var openWindows: (() -> [Window])?
        var log: [String] = []
        /// The chat's id, or "Messages".
        var chats: [String] = []
        var chatPlace: CommentMentionRoute.Environment.ChatPlace = .chats
        /// A wait seen going round is a wait that held.
        var polls = 0
        var onCatchUp: (() -> Void)?

        init() { wire() }

        private func wire() {
            window?.onChat = { [weak self] id in self?.chats.append(id ?? "Messages") }
        }

        func environment(
            accountWait: Duration = .seconds(5), catchUpWait: Duration = .seconds(5), chatWait: Duration = .seconds(5)
        ) -> CommentMentionRoute.Environment {
            // Strong: the route's work may go on past the route (`within`) and past the test. The
            // script holds no route, so nothing keeps itself alive.
            var environment = CommentMentionRoute.Environment(
                account: { [self] in account },
                catchUp: { [self] in
                    log.append("catchUp")
                    onCatchUp?()
                    if storedAfterCatchUp { stored = true }
                    if let caughtUp { return caughtUp }
                    await gate.wait()
                    return heldAnswer
                },
                target: { [self] tap in
                    log.append("target")
                    return stored ? CommentMentionTarget(host: tap.host, comment: tap.comment, page: CommentMentionRouteTests.page) : nil
                },
                stillValid: { [self] _ in valid },
                window: { [self] sceneID in
                    requestedSceneIDs.append(sceneID)
                    if let windowForScene { return windowForScene(sceneID) }
                    return window
                },
                windows: { [self] in
                    if let openWindows { return openWindows().map { $0 as any CommentMentionWindow } }
                    return window.map { [$0 as any CommentMentionWindow] } ?? []
                },
                chatPlace: { [self] _ in chatPlace },
                changes: { [self] _ in changes },
                accountWait: accountWait, catchUpWait: catchUpWait, chatWait: chatWait,
                poll: { [self] in
                    polls += 1
                    // A poll's interval inside the route's bounded waits.
                    try? await Task.sleep(for: .milliseconds(5))
                }
            )
            if let deadline { environment.wait = { _ in await deadline.wait() } }
            return environment
        }
    }

    private func tap(account: String = Self.account) -> CommentMentionTap {
        CommentMentionTap(
            accountID: account, conversationID: "00000000-0000-7000-8000-0000000000c1", messageID: "00000000-0000-7000-8000-0000000000d1",
            host: Self.host, comment: Self.comment
        )
    }

    private func settled(_ route: CommentMentionRoute) async throws {
        try await eventually("the route ends") { !route.isPending }
    }

    /// The deadline guards against a hang; it is never a measurement.
    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw RouteTimeout(what: what) }
            // A poll's interval.
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    struct RouteTimeout: Error { let what: String }

    // MARK: Opening

    @Test func test30_test31c_aWarmTapOpensTheStoredCardsPageAtTheComment() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        let opened = try #require(script.window?.opened.first)
        #expect(script.window?.opened.count == 1, "one tab, one sheet")
        #expect(opened == CommentMentionTarget(host: Self.host, comment: Self.comment, page: Self.page))
        #expect(script.chats.isEmpty)
        #expect(script.window?.checks == [true], "the check ran again in the opening turn")
    }

    @Test func test31_test29_aColdTapWaitsForTheAccountTheCardAndTheWindow() async throws {
        let script = Script()
        script.account = .loading
        script.window = nil
        script.stored = false
        script.storedAfterCatchUp = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("waiting for the account") { script.polls >= 3 }
        #expect(script.log.isEmpty)
        script.account = .ready(Self.account.uppercased())
        try await eventually("the card is looked up") { script.log == ["catchUp", "target"] }
        let window = Window()
        script.window = window
        let before = script.polls
        try await eventually("waiting for the window") { script.polls >= before + 3 }
        #expect(window.opened.isEmpty && route.isPending)
        window.isReadyForCommentMention = true
        try await settled(route)
        #expect(window.opened.count == 1)
        #expect(script.chats.isEmpty)
    }

    @Test func test31a_everyTapReadsAfterAFreshCatchUp() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        route.take(tap())
        try await settled(route)
        #expect(script.log == ["catchUp", "target", "catchUp", "target"])
        #expect(script.window?.opened.count == 2)
    }

    // MARK: The chat path

    @Test func test28_test31f_signedOutOrAnotherAccountTakesTheChatPathWithNoCatchUp() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        script.account = .elsewhere
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        script.account = .ready("00000000-0000-7000-8000-0000000000ff")
        route.take(tap())
        try await settled(route)
        #expect(script.chats.count == 2)
        #expect(script.log.isEmpty, "no catch-up, no look-up")
        #expect(script.window?.opened.isEmpty == true)
    }

    @Test func test28_test31b_aCardNoLongerThereOrAFailedCatchUpTakesTheChatPath() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        // Unsent, hidden, under Hide Media, blocked, or never arrived.
        script.stored = false
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(script.chats.count == 1)
        // Offline: the catch-up fails.
        script.stored = true
        script.caughtUp = false
        route.take(tap())
        try await settled(route)
        #expect(script.chats.count == 2)
        #expect(script.log == ["catchUp", "target", "catchUp"])
        #expect(script.window?.opened.isEmpty == true)
    }

    @Test func test31b_aCatchUpPastTheWaitIsUnknownAndTakesTheChatPath() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        script.caughtUp = nil
        let route = CommentMentionRoute(script.environment(catchUpWait: .milliseconds(50)))
        route.take(tap())
        try await settled(route)
        #expect(script.chats.count == 1)
        #expect(!script.log.contains("target"), "nothing is looked up on an unknown outcome")
        script.gate.open()
    }

    @Test func test31d_aCheckThatFailsInTheOpeningTurnTakesTheChatPathAndOpensNoTab() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        script.valid = false
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(script.chats.count == 1)
        #expect(script.window?.opened.isEmpty == true)
    }

    @Test func test28_aBlockOrHideBetweenTheLookUpAndTheOpeningTurnTakesTheChatPath() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        let route = CommentMentionRoute(script.environment())
        // A block lands between the look-up and the opening turn's check.
        script.valid = true
        script.onCatchUp = { [weak script] in script?.valid = true }
        route.take(tap())
        try await settled(route)
        #expect(window.opened.count == 1)
        script.onCatchUp = { [weak script] in script?.valid = false }
        route.take(tap())
        try await settled(route)
        #expect(window.opened.count == 1)
        #expect(script.chats.count == 1)
    }

    /// The card is looked up again after the wait for the window.
    @Test func test28_c1_3_anUnsendWhileWaitingForTheWindowTakesTheChatPath() async throws {
        let script = Script()
        let window = try #require(script.window)
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("waiting for the window") { script.log == ["catchUp", "target"] }
        script.changes += 1
        script.stored = false
        window.isReadyForCommentMention = true
        try await settled(route)
        #expect(script.log == ["catchUp", "target", "target"])
        #expect(window.opened.isEmpty)
        #expect(script.chats.count == 1)
        script.stored = true
        window.isReadyForCommentMention = false
        route.take(tap())
        try await eventually("waiting for the window") { script.log.count == 5 }
        script.changes += 1
        window.isReadyForCommentMention = true
        try await settled(route)
        #expect(script.log.suffix(3) == ["catchUp", "target", "target"])
        #expect(window.opened.count == 1)
    }

    @Test func test28_c1_3_anUnsendDuringTheSheetsDismissalTakesTheChatPath() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        window.defers = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("handed to the window") { window.deferred.count == 1 }
        script.changes += 1
        window.runDeferred()
        #expect(window.checks == [false])
        #expect(window.opened.isEmpty)
        #expect(script.chats.count == 1)
        #expect(!route.isPending)
    }

    // MARK: Cancelled

    /// Going to the background, or a newer tap, before the opening turn: that turn does nothing,
    /// not even the chat path.
    @Test func test31e_c1_5_aRouteCancelledBeforeItsOpeningTurnDoesNothing() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        window.defers = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("handed to the window") { window.deferred.count == 1 }
        #expect(route.isPending)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(!route.isPending)
        window.runDeferred()
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty)
        route.take(tap())
        try await eventually("the first handed over") { window.deferred.count == 1 }
        var second = tap()
        second.comment = UUID(uuidString: "00000000-0000-7000-8000-0000000000dd")!
        route.take(second)
        try await eventually("the second handed over") { window.deferred.count == 2 }
        window.runDeferred()
        #expect(window.opened.map(\.comment) == [second.comment])
        #expect(script.chats.isEmpty)
        #expect(!route.isPending)
    }

    @Test func test31e_goingToTheBackgroundBeforeTheRouteRunsCancelsIt() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        script.caughtUp = nil
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("catching up") { script.log == ["catchUp"] }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(!route.isPending)
        script.gate.open()
        // "Nothing happens" (docs/testing.md): a slow run only waits longer.
        try await Task.sleep(for: .milliseconds(100))
        #expect(script.window?.opened.isEmpty == true)
        #expect(script.chats.isEmpty)
    }

    @Test func test31e_somethingElseStartedInTheWindowFirstWins() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        script.onCatchUp = { [weak window] in window?.mark = "tab 2" }
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty)
    }

    /// A cancelled task still runs its body, so a catch-up's task can get its first turn after its
    /// route has ended.
    @Test func test31e_aRouteCancelledBeforeItsCatchUpBeginsStartsNone() async throws {
        let script = Script()
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        route.cancel()
        #expect(!route.isPending)
        await route.lastTask?.value
        #expect(script.log.isEmpty, "\(script.log)")
        #expect(script.window?.opened.isEmpty == true)
        #expect(script.chats.isEmpty)
    }

    /// Such a tap goes to the chat path without waiting on anything. Cancelled in the turn it was
    /// taken, it opens no chat.
    @Test func test31e_c31_1_aChatPathCancelledInTheTurnItWasTakenOpensNothing() async throws {
        for account: CommentMentionRoute.Environment.Account in [.elsewhere, .ready("00000000-0000-7000-8000-00000000000b")] {
            let script = Script()
            script.account = account
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            route.cancel()
            await route.lastTask?.value
            #expect(window.chatChecks.isEmpty, "\(account): nothing handed to the window")
            #expect(script.chats.isEmpty, "\(account)")
            #expect(!route.isPending, "\(account)")
        }
    }

    /// The wait runs out before the work's task gets its first turn. The two tasks are released in
    /// that order, so nothing here rests on the scheduler.
    @Test func test31e_c31_2_aRaceOverBeforeTheWorksFirstTurnStartsNoWork() async throws {
        let log = Script()
        let gates = (work: Gate(), wait: Gate())
        let held = Held()
        let race = Task { @MainActor in
            await CommentMentionRoute.within(
                .seconds(5), wait: { _ in },
                start: { job in
                    let gate = held.tasks.isEmpty ? gates.work : gates.wait
                    let task = Task { @MainActor in
                        await gate.wait()
                        await job()
                    }
                    held.tasks.append(task)
                    return task
                }
            ) {
                log.log.append("work")
                return true
            }
        }
        try await eventually("both tasks started") { held.tasks.count == 2 }
        gates.wait.open()
        #expect(await race.value == false, "the wait answered first")
        gates.work.open()
        await held.tasks[0].value
        #expect(log.log.isEmpty, "the work never started")
    }

    /// Following a link or going Back in the same tab must move the window's mark.
    @Test func test31e_c3_2_aNavigationInTheSameTabDuringTheCatchUpWins() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        script.onCatchUp = { [weak window] in window?.actions += 1 }
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
    }

    /// Theirs still wins when the catch-up fails, runs past its wait, or finds no card: no chat
    /// path.
    @Test func test31e_c4_2_somethingStartedDuringTheCatchUpWinsOverEveryChatPath() async throws {
        for outcome in ["failed", "past the wait", "no card", "another tab"] {
            let script = Script()
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            script.onCatchUp = { [weak window] in
                guard let window else { return }
                if outcome == "another tab" { window.mark = "tab 2" } else { window.actions += 1 }
            }
            switch outcome {
            case "failed", "another tab": script.caughtUp = false
            case "past the wait": script.caughtUp = nil
            default: script.stored = false
            }
            let route = CommentMentionRoute(script.environment(catchUpWait: .milliseconds(50)))
            route.take(tap())
            try await settled(route)
            #expect(script.chats.isEmpty, "\(outcome): cancelled, not the chat path")
            #expect(window.opened.isEmpty, "\(outcome)")
            script.gate.open()
        }
    }

    @Test func test31e_c4_2_withNothingStartedTheChatPathStays() async throws {
        for outcome in ["failed", "no card"] {
            let script = Script()
            script.window?.isReadyForCommentMention = true
            if outcome == "failed" { script.caughtUp = false } else { script.stored = false }
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await settled(route)
            #expect(script.chats.count == 1, "\(outcome)")
        }
    }

    /// The mark is the window's first ready turn, not the catch-up's end: what the person started
    /// in the restored window meanwhile must count.
    @Test func test31e_c5_3_aColdTapMarksTheWindowsFirstReadyTurnDuringTheCatchUp() async throws {
        let cases: [(outcome: String, change: String)] = [
            ("caught up", "a link"), ("caught up", "another tab"), ("failed", "a link"), ("past the wait", "a link"),
        ]
        for (outcome, change) in cases {
            let script = Script()
            // A cold start: the saved tabs are not in yet.
            let window = try #require(script.window)
            script.caughtUp = nil
            script.heldAnswer = outcome == "caught up"
            if outcome == "past the wait" { script.deadline = Gate() }
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(outcome): catching up") { script.log == ["catchUp"] }
            window.isReadyForCommentMention = true
            try await eventually("\(outcome): the window's first ready turn is marked") { window.marksRead > 0 }
            if change == "another tab" { window.mark = "tab 2" } else { window.actions += 1 }
            if let deadline = script.deadline { deadline.open() } else { script.gate.open() }
            try await settled(route)
            #expect(window.opened.isEmpty, "\(outcome), \(change): theirs wins")
            #expect(script.chats.isEmpty, "\(outcome), \(change): cancelled, not the chat path")
            script.gate.open()
        }
    }

    /// The window comes up while the account is still loading, and the catch-up runs past its wait.
    @Test func test31e_c5_3_aColdTapMarksTheWindowsFirstReadyTurnWhileTheAccountLoads() async throws {
        let script = Script()
        let window = try #require(script.window)
        script.account = .loading
        script.caughtUp = nil
        script.deadline = Gate()
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        window.isReadyForCommentMention = true
        try await eventually("the window's first ready turn is marked") { window.marksRead > 0 }
        window.actions += 1
        script.account = .ready(Self.account)
        try await eventually("catching up") { script.log == ["catchUp"] }
        script.deadline?.open()
        try await settled(route)
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
        script.gate.open()
    }

    @Test func test31e_c5_3_aColdTapWithNothingStartedStillOpensOrTakesTheChatPath() async throws {
        for outcome in ["caught up", "failed"] {
            let script = Script()
            let window = try #require(script.window)
            script.caughtUp = nil
            script.heldAnswer = outcome == "caught up"
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(outcome): catching up") { script.log == ["catchUp"] }
            window.isReadyForCommentMention = true
            try await eventually("\(outcome): the window's first ready turn is marked") { window.marksRead > 0 }
            script.gate.open()
            try await settled(route)
            if outcome == "caught up" {
                #expect(window.opened.count == 1)
                #expect(script.chats.isEmpty)
            } else {
                #expect(window.opened.isEmpty)
                #expect(script.chats.count == 1)
            }
        }
    }

    /// The change comes in the ready turn itself, before any poll can run.
    @Test func test31e_c6_4_somethingStartedInTheWindowsReadyTurnWins() async throws {
        let cases: [(outcome: String, change: String)] = [
            ("caught up", "a link"), ("caught up", "another tab"), ("failed", "a link"), ("failed", "another tab"),
        ]
        for (outcome, change) in cases {
            let script = Script()
            let window = try #require(script.window)
            script.caughtUp = nil
            script.heldAnswer = outcome == "caught up"
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(outcome), \(change): catching up") { script.log == ["catchUp"] }
            window.isReadyForCommentMention = true
            if change == "another tab" { window.mark = "tab 2" } else { window.actions += 1 }
            script.gate.open()
            try await settled(route)
            #expect(window.opened.isEmpty, "\(outcome), \(change): theirs wins")
            #expect(script.chats.isEmpty, "\(outcome), \(change): cancelled, not the chat path")
        }
    }

    /// Typing in the address field while the saved tabs still load counts too: the count is the
    /// tap's, not the ready turn's.
    @Test func test31e_c6_4_somethingStartedBeforeTheWindowIsReadyWins() async throws {
        for outcome in ["caught up", "failed"] {
            let script = Script()
            let window = try #require(script.window)
            script.caughtUp = nil
            script.heldAnswer = outcome == "caught up"
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(outcome): catching up") { script.log == ["catchUp"] }
            window.actions += 1
            window.isReadyForCommentMention = true
            script.gate.open()
            try await settled(route)
            #expect(window.opened.isEmpty, "\(outcome): theirs wins")
            #expect(script.chats.isEmpty, "\(outcome): cancelled, not the chat path")
        }
    }

    /// The chat path compares with the tap too; with nothing started it waits for the window, then
    /// opens the chat.
    @Test func test31e_c6_4_aChatPathBeforeTheWindowIsReadyComparesWithTheTap() async throws {
        for started in [true, false] {
            let script = Script()
            let window = try #require(script.window)
            script.caughtUp = false
            if started { script.onCatchUp = { [weak window] in window?.actions += 1 } }
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            if started {
                try await settled(route)
                #expect(script.chats.isEmpty, "started: cancelled, not the chat path")
                continue
            }
            try await eventually("the chat path waits for the window") { script.log == ["catchUp"] && script.polls >= 3 }
            #expect(script.chats.isEmpty && route.isPending)
            window.isReadyForCommentMention = true
            try await settled(route)
            #expect(script.chats == [tap().conversationID])
            #expect(window.opened.isEmpty)
        }
    }

    /// While the chat path waits for the chat, what the person starts, an account switch, the
    /// background or a newer tap ends it with nothing opened.
    @Test func test31e_c6_3_theChatPathsWaitStaysUnderTheRoutesChecks() async throws {
        for event in ["a link", "another tab", "an account switch", "the background", "a newer tap"] {
            let script = Script()
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            script.caughtUp = false
            script.chatPlace = .missing
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(event): the chat path waits for the chat") { script.polls >= 3 }
            #expect(script.chats.isEmpty && route.isPending, "\(event): nothing opened yet")
            switch event {
            case "a link": window.actions += 1
            case "another tab": window.mark = "tab 2"
            case "an account switch": script.account = .ready("00000000-0000-7000-8000-0000000000ff")
            case "the background": NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            default: route.take(tap())
            }
            // The chat arrives.
            script.chatPlace = .chats
            try await settled(route)
            if event == "a newer tap" {
                #expect(script.chats.count == 1, "only the newer tap's chat path opens")
            } else {
                #expect(script.chats.isEmpty, "\(event): cancelled, not the chat path")
            }
            #expect(window.opened.isEmpty, "\(event)")
        }
    }

    /// Up to the turn that opens the chat.
    @Test func test31e_c6_3_somethingStartedWhileTheChatPathsSheetGivesWayWins() async throws {
        for event in ["nothing", "a link", "an account switch", "the background"] {
            let script = Script()
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            window.defersChat = true
            script.caughtUp = false
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(event): handed to the window") { window.deferredChats.count == 1 }
            #expect(route.isPending, "\(event)")
            switch event {
            case "a link": window.actions += 1
            case "an account switch": script.account = .ready("00000000-0000-7000-8000-0000000000ff")
            case "the background": NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            default: break
            }
            window.runDeferredChats()
            if event == "nothing" {
                #expect(window.chatChecks == [true])
                #expect(script.chats == [tap().conversationID])
            } else {
                #expect(window.chatChecks == [false], "\(event)")
                #expect(script.chats.isEmpty, "\(event): cancelled, not the chat path")
            }
            #expect(!route.isPending, "\(event)")
        }
    }

    /// The card is unsent while a sheet gives way, and the chat path must wait for its chat under
    /// the route's checks.
    @Test func test31e_c6_3_aChatPathFromTheOpeningTurnWaitsUnderTheRoutesChecks() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        window.defers = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("handed to the window") { window.deferred.count == 1 }
        script.changes += 1
        script.chatPlace = .missing
        window.runDeferred()
        #expect(window.checks == [false])
        #expect(route.isPending, "waiting for the chat")
        window.actions += 1
        script.chatPlace = .chats
        try await settled(route)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
        #expect(window.opened.isEmpty)
    }

    /// Messages opens once the wait has run out or the chat is a request; before the account step
    /// (signed out) it waits for no chat.
    @Test func test31e_c6_3_withNothingStartedTheChatPathOpensTheChatOrMessages() async throws {
        for place in ["arrives", "never arrives", "a request", "signed out"] {
            let script = Script()
            script.window?.isReadyForCommentMention = true
            script.caughtUp = false
            script.chatPlace = place == "a request" ? .requests : .missing
            if place == "signed out" { script.account = .elsewhere }
            let route = CommentMentionRoute(script.environment(chatWait: place == "never arrives" ? .milliseconds(50) : .seconds(5)))
            route.take(tap())
            if place == "arrives" {
                try await eventually("the chat path waits for the chat") { script.polls >= 3 }
                #expect(script.chats.isEmpty)
                script.chatPlace = .chats
            }
            try await settled(route)
            #expect(script.chats == [place == "arrives" ? tap().conversationID : "Messages"], "\(place)")
        }
    }

    @Test func test31e_c3_2_anActionDuringTheSheetsDismissalWins() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        window.defers = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("handed to the window") { window.deferred.count == 1 }
        window.actions += 1
        window.runDeferred()
        #expect(window.checks == [false])
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
        #expect(!route.isPending)
    }

    @Test func test31f_c3_3_aSignOutWhileWaitingForTheWindowCancelsTheRoute() async throws {
        let script = Script()
        let window = try #require(script.window)
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("waiting for the window") { script.log == ["catchUp", "target"] }
        script.account = .elsewhere
        window.isReadyForCommentMention = true
        try await settled(route)
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
    }

    @Test func test31f_c3_3_anAccountSwitchDuringTheSheetsDismissalCancelsTheRoute() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        window.defers = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("handed to the window") { window.deferred.count == 1 }
        script.account = .ready("00000000-0000-7000-8000-0000000000ff")
        window.runDeferred()
        #expect(window.checks == [false])
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
        #expect(!route.isPending)
    }

    @Test func test31f_aSignOutAfterTheAccountStepCancelsTheRoute() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        script.onCatchUp = { [weak script] in script?.account = .elsewhere }
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(script.window?.opened.isEmpty == true)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
    }

    @Test func aNewerTapReplacesOneStillWaiting() async throws {
        let script = Script()
        let window = try #require(script.window)
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("the first waits for the window") { script.log == ["catchUp", "target"] }
        var second = tap()
        second.comment = UUID(uuidString: "00000000-0000-7000-8000-0000000000dd")!
        route.take(second)
        try await eventually("the second waits too") { script.log.count == 4 }
        window.isReadyForCommentMention = true
        try await settled(route)
        #expect(window.opened.map(\.comment) == [second.comment])
    }

    @Test func anAccountThatNeverLoadsTakesTheChatPathAfterTheWait() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        script.account = .loading
        let route = CommentMentionRoute(script.environment(accountWait: .milliseconds(50)))
        route.take(tap())
        try await settled(route)
        #expect(script.chats.count == 1)
        #expect(script.log.isEmpty)
    }

    // MARK: The live window

    /// The address field is already focused at the tap; both inputs reach the browser's window and
    /// its watcher.
    @Test func test31e_c7_3_aKeyOrTypingInAFocusedFieldDuringTheCatchUpWins() async throws {
        for input in ["a key", "typing"] {
            let live = LiveActivityWindow()
            defer { live.close() }
            try #require(live.field.isFirstResponder, "\(input): the address field has the keys")
            let script = Script()
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            // The browser's count (`notePersonAction`), fed only by the window's watcher.
            live.onAction = { [weak window] in window?.actions += 1 }
            script.onCatchUp = {
                if input == "a key" { live.press(.began) } else { live.field.insertText("a") }
            }
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await settled(route)
            #expect(live.count > 0, "\(input): counted")
            #expect(window.opened.isEmpty, "\(input)")
            #expect(script.chats.isEmpty, "\(input): cancelled, not the chat path")
        }
    }

    /// Plain setting the focused field's text is not the person.
    @Test func test31e_c7_3_plainChangingAFocusedFieldDuringTheCatchUpDoesNotCancel() async throws {
        let live = LiveActivityWindow()
        defer { live.close() }
        try #require(live.field.isFirstResponder, "the address field has the keys")
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        live.onAction = { [weak window] in window?.actions += 1 }
        script.onCatchUp = { live.field.text = "nytimes.com" }
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(live.count == 0)
        #expect(window.opened.count == 1)
    }

    // MARK: The live checks

    @Test func theAccountStatesMapAsTheDesignSays() {
        typealias E = CommentMentionRoute.Environment
        #expect(E.account(of: .loading) == .loading)
        #expect(E.account(of: .signedOut) == .elsewhere)
        #expect(E.account(of: .banned) == .elsewhere)
        #expect(E.account(of: .signInAgain) == .elsewhere)
    }

    // MARK: Window pick (multi-window)

    @Test func pickWindowPrefersSceneIDOverKeyAndRecency() {
        let candidates = [
            CommentMentionRoute.WindowCandidate(window: "A", sceneID: "scene-a", isKeyWindow: true, isForegroundActive: true),
            CommentMentionRoute.WindowCandidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: true),
            CommentMentionRoute.WindowCandidate(window: "C", sceneID: "scene-c", isKeyWindow: false, isForegroundActive: false),
        ]
        let picked = CommentMentionRoute.pickWindow(
            candidates: candidates, connectedSceneIDs: ["scene-a", "scene-b", "scene-c"],
            sceneID: "scene-c", recentSceneIDs: ["scene-b", "scene-a"]
        )
        #expect(picked == "C")
    }

    @Test func pickWindowFallsBackToMostRecentlyActivatedWhenNoSceneID() {
        let candidates = [
            CommentMentionRoute.WindowCandidate(window: "A", sceneID: "scene-a", isKeyWindow: true, isForegroundActive: true),
            CommentMentionRoute.WindowCandidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: true),
        ]
        let picked = CommentMentionRoute.pickWindow(
            candidates: candidates, connectedSceneIDs: ["scene-a", "scene-b"],
            sceneID: nil, recentSceneIDs: ["scene-b", "scene-a"]
        )
        #expect(picked == "B")
    }

    @Test func pickWindowFallsBackToRecencyWhenSceneIDIsUnknown() {
        let candidates = [
            CommentMentionRoute.WindowCandidate(window: "A", sceneID: "scene-a", isKeyWindow: true, isForegroundActive: true),
            CommentMentionRoute.WindowCandidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: true),
        ]
        let picked = CommentMentionRoute.pickWindow(
            candidates: candidates, connectedSceneIDs: ["scene-a", "scene-b"],
            sceneID: "scene-gone", recentSceneIDs: ["scene-b", "scene-a"]
        )
        #expect(picked == "B")
        let afterClose = CommentMentionRoute.pickWindow(
            candidates: candidates, connectedSceneIDs: ["scene-a", "scene-b"],
            sceneID: "scene-gone", recentSceneIDs: ["scene-closed", "scene-b", "scene-a"]
        )
        #expect(afterClose == "B")
    }

    @Test func pickWindowUsesExistingOrderWhenNothingRecorded() {
        typealias Candidate = CommentMentionRoute.WindowCandidate<String>
        let connected: Set<String> = ["scene-a", "scene-b"]
        let withKey = [
            Candidate(window: "A", sceneID: "scene-a", isKeyWindow: false, isForegroundActive: true),
            Candidate(window: "B", sceneID: "scene-b", isKeyWindow: true, isForegroundActive: true),
        ]
        #expect(CommentMentionRoute.pickWindow(candidates: withKey, connectedSceneIDs: connected, sceneID: nil, recentSceneIDs: []) == "B")

        let withActive = [
            Candidate(window: "A", sceneID: "scene-a", isKeyWindow: false, isForegroundActive: false),
            Candidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: true),
        ]
        #expect(CommentMentionRoute.pickWindow(candidates: withActive, connectedSceneIDs: connected, sceneID: nil, recentSceneIDs: []) == "B")

        let noneActive = [
            Candidate(window: "A", sceneID: "scene-a", isKeyWindow: false, isForegroundActive: false),
            Candidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: false),
        ]
        #expect(CommentMentionRoute.pickWindow(candidates: noneActive, connectedSceneIDs: connected, sceneID: nil, recentSceneIDs: []) == "A")
        #expect(CommentMentionRoute.pickWindow(candidates: [Candidate](), connectedSceneIDs: [], sceneID: nil, recentSceneIDs: []) == nil)
    }

    /// A retained browser whose scene disconnected is never picked, even when its stale scene id
    /// matches the tap.
    @Test func pickWindowExcludesRetainedDisconnectedBrowser() {
        typealias Candidate = CommentMentionRoute.WindowCandidate<String>
        let connected: Set<String> = ["scene-a", "scene-b"]
        let candidates = [
            Candidate(window: "Stale", sceneID: "scene-stale", isConnected: false, isKeyWindow: true, isForegroundActive: true),
            Candidate(window: "Detached", sceneID: nil, isConnected: false, isKeyWindow: true, isForegroundActive: true),
            Candidate(window: "A", sceneID: "scene-a", isKeyWindow: false, isForegroundActive: false),
            Candidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: true),
        ]
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: candidates, connectedSceneIDs: connected,
                sceneID: "scene-stale", recentSceneIDs: ["scene-b", "scene-a"]
            ) == "B"
        )
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: candidates, connectedSceneIDs: connected,
                sceneID: nil, recentSceneIDs: ["scene-stale", "scene-b", "scene-a"]
            ) == "B"
        )
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: candidates, connectedSceneIDs: connected,
                sceneID: nil, recentSceneIDs: []
            ) == "B"
        )
        // A scene id missing from `connectedSceneIDs` excludes a candidate that was not flagged.
        let unflaggedStale = [
            Candidate(window: "Stale", sceneID: "scene-stale", isKeyWindow: true, isForegroundActive: true),
            Candidate(window: "A", sceneID: "scene-a", isKeyWindow: false, isForegroundActive: true),
            Candidate(window: "B", sceneID: "scene-b", isKeyWindow: false, isForegroundActive: true),
        ]
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: unflaggedStale, connectedSceneIDs: connected,
                sceneID: "scene-stale", recentSceneIDs: ["scene-b", "scene-a"]
            ) == "B"
        )
        // A browser from an older, disconnected instance of a reconnected session, while the
        // reconnected scene has no browser yet.
        let reconnecting = [
            Candidate(window: "OldB", sceneID: "scene-b", isConnected: false, isKeyWindow: true, isForegroundActive: true),
            Candidate(window: "A", sceneID: "scene-a", isKeyWindow: true, isForegroundActive: true),
        ]
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: reconnecting, connectedSceneIDs: ["scene-a", "scene-b"],
                sceneID: "scene-b", recentSceneIDs: ["scene-a"]
            ) == nil
        )
    }

    /// Nil, not another ready window; once the scene disconnects, recency wins.
    @Test func pickWindowReturnsNilWhileConnectedTargetSceneHasNoBrowserYet() {
        typealias Candidate = CommentMentionRoute.WindowCandidate<String>
        let candidates = [
            Candidate(window: "Other", sceneID: "scene-other", isKeyWindow: true, isForegroundActive: true),
        ]
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: candidates, connectedSceneIDs: ["scene-other", "scene-target"],
                sceneID: "scene-target", recentSceneIDs: ["scene-other"]
            ) == nil
        )
        #expect(
            CommentMentionRoute.pickWindow(
                candidates: candidates, connectedSceneIDs: ["scene-other"],
                sceneID: "scene-target", recentSceneIDs: ["scene-other"]
            ) == "Other"
        )
    }

    /// The tapped scene is connected (first not built, then not ready) while another window is
    /// ready.
    @Test func aConnectedTargetSceneNotReadyYetWaitsInsteadOfOpeningInAnotherReadyWindow() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            script.caughtUp = caughtUp
            let other = Window()
            other.isReadyForCommentMention = true
            let target = Window()
            var otherChats: [String?] = []
            var targetChats: [String?] = []
            other.onChat = { otherChats.append($0) }
            target.onChat = { targetChats.append($0) }
            var targetBuilt = false
            script.openWindows = { targetBuilt ? [other, target] : [other] }
            script.windowForScene = { sceneID in
                var candidates = [
                    CommentMentionRoute.WindowCandidate(
                        window: other, sceneID: "scene-other", isKeyWindow: true, isForegroundActive: true
                    ),
                ]
                if targetBuilt {
                    candidates.append(
                        CommentMentionRoute.WindowCandidate(
                            window: target, sceneID: "scene-target", isKeyWindow: false, isForegroundActive: true
                        )
                    )
                }
                return CommentMentionRoute.pickWindow(
                    candidates: candidates, connectedSceneIDs: ["scene-other", "scene-target"],
                    sceneID: sceneID, recentSceneIDs: ["scene-other"]
                )
            }
            let route = CommentMentionRoute(script.environment())
            route.take(tap(), sceneID: "scene-target")
            try await eventually("\(caughtUp): waiting while tapped scene has no browser yet") {
                script.polls >= 3 && script.log.contains("catchUp")
            }
            #expect(other.opened.isEmpty, "\(caughtUp): must not open in another ready window")
            #expect(otherChats.isEmpty, "\(caughtUp): must not open chat in another ready window")
            #expect(route.isPending, "\(caughtUp)")
            targetBuilt = true
            let beforeReady = script.polls
            try await eventually("\(caughtUp): waiting while tapped browser is not ready") {
                script.polls >= beforeReady + 2
            }
            #expect(other.opened.isEmpty && target.opened.isEmpty, "\(caughtUp)")
            #expect(otherChats.isEmpty && targetChats.isEmpty, "\(caughtUp)")
            #expect(route.isPending, "\(caughtUp)")
            target.isReadyForCommentMention = true
            try await settled(route)
            if caughtUp {
                #expect(target.opened.count == 1)
                #expect(other.opened.isEmpty)
                #expect(targetChats.isEmpty && otherChats.isEmpty)
            } else {
                #expect(targetChats == [tap().conversationID])
                #expect(otherChats.isEmpty)
                #expect(target.opened.isEmpty && other.opened.isEmpty)
            }
        }
    }

    /// The fallback window has marks and action counts of its own, which must not cancel the route.
    @Test func tappedWindowDisconnectingDuringCatchUpOpensInFallbackWindowWithDifferentBaseline() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            script.caughtUp = nil
            script.heldAnswer = caughtUp
            let tapped = Window()
            tapped.isReadyForCommentMention = true
            tapped.mark = "tapped-tab"
            tapped.actions = 2
            let fallback = Window()
            fallback.isReadyForCommentMention = true
            fallback.mark = "fallback-tab"
            fallback.actions = 7
            var tappedChats: [String?] = []
            var fallbackChats: [String?] = []
            tapped.onChat = { tappedChats.append($0) }
            fallback.onChat = { fallbackChats.append($0) }
            var tappedConnected = true
            script.openWindows = { tappedConnected ? [tapped, fallback] : [fallback] }
            script.windowForScene = { sceneID in
                let connected: Set<String> = tappedConnected ? ["scene-1", "scene-2"] : ["scene-2"]
                let candidates = [
                    CommentMentionRoute.WindowCandidate(
                        window: tapped, sceneID: "scene-1", isConnected: tappedConnected,
                        isKeyWindow: true, isForegroundActive: true
                    ),
                    CommentMentionRoute.WindowCandidate(
                        window: fallback, sceneID: "scene-2", isConnected: true,
                        isKeyWindow: false, isForegroundActive: true
                    ),
                ]
                return CommentMentionRoute.pickWindow(
                    candidates: candidates, connectedSceneIDs: connected,
                    sceneID: sceneID, recentSceneIDs: tappedConnected ? ["scene-1", "scene-2"] : ["scene-2"]
                )
            }
            let route = CommentMentionRoute(script.environment())
            route.take(tap(), sceneID: "scene-1")
            try await eventually("\(caughtUp): catching up") { script.log == ["catchUp"] }
            tappedConnected = false
            script.gate.open()
            try await settled(route)
            if caughtUp {
                #expect(fallback.opened.count == 1)
                #expect(fallback.checks == [true])
                #expect(tapped.opened.isEmpty)
                #expect(tappedChats.isEmpty && fallbackChats.isEmpty)
            } else {
                #expect(fallbackChats == [tap().conversationID])
                #expect(fallback.chatChecks == [true])
                #expect(tappedChats.isEmpty)
                #expect(tapped.opened.isEmpty && fallback.opened.isEmpty)
            }
        }
    }

    @Test func actionInFallbackWindowAfterDisconnectStillCancelsInOpeningTurn() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            script.caughtUp = nil
            script.heldAnswer = caughtUp
            let tapped = Window()
            tapped.isReadyForCommentMention = true
            tapped.mark = "tapped-tab"
            tapped.actions = 2
            let fallback = Window()
            fallback.isReadyForCommentMention = true
            fallback.mark = "fallback-tab"
            fallback.actions = 7
            fallback.defers = caughtUp
            fallback.defersChat = !caughtUp
            var fallbackChats: [String?] = []
            fallback.onChat = { fallbackChats.append($0) }
            var tappedConnected = true
            script.openWindows = { tappedConnected ? [tapped, fallback] : [fallback] }
            script.windowForScene = { sceneID in
                let connected: Set<String> = tappedConnected ? ["scene-1", "scene-2"] : ["scene-2"]
                let candidates = [
                    CommentMentionRoute.WindowCandidate(
                        window: tapped, sceneID: "scene-1", isConnected: tappedConnected,
                        isKeyWindow: true, isForegroundActive: true
                    ),
                    CommentMentionRoute.WindowCandidate(
                        window: fallback, sceneID: "scene-2", isConnected: true,
                        isKeyWindow: false, isForegroundActive: true
                    ),
                ]
                return CommentMentionRoute.pickWindow(
                    candidates: candidates, connectedSceneIDs: connected,
                    sceneID: sceneID, recentSceneIDs: ["scene-2"]
                )
            }
            let route = CommentMentionRoute(script.environment())
            route.take(tap(), sceneID: "scene-1")
            try await eventually("\(caughtUp): catching up") { script.log == ["catchUp"] }
            tappedConnected = false
            script.gate.open()
            if caughtUp {
                try await eventually("handed to fallback") { fallback.deferred.count == 1 }
                fallback.actions += 1
                fallback.runDeferred()
                #expect(fallback.checks == [false])
            } else {
                try await eventually("chat handed to fallback") { fallback.deferredChats.count == 1 }
                fallback.actions += 1
                fallback.runDeferredChats()
                #expect(fallback.chatChecks == [false])
            }
            #expect(fallback.opened.isEmpty)
            #expect(fallbackChats.isEmpty)
            #expect(!route.isPending)
        }
    }

    /// No browser exists at `take`. One that appears during the catch-up is counted from zero, so
    /// its already-incremented count cancels the route.
    @Test func coldLaunchWindowCreatedDuringCatchUpCancelsWhenUserActsBeforeCatchUpEnds() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            script.window = nil
            script.caughtUp = nil
            script.heldAnswer = caughtUp
            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(caughtUp): catching up") { script.log == ["catchUp"] }
            let window = Window()
            window.isReadyForCommentMention = true
            window.actions = 1
            script.window = window
            var windowChats: [String?] = []
            window.onChat = { id in
                windowChats.append(id)
                script.chats.append(id ?? "Messages")
            }
            script.gate.open()
            try await settled(route)
            #expect(window.opened.isEmpty, "\(caughtUp): must not open over the person's work")
            #expect(windowChats.isEmpty, "\(caughtUp): cancelled, not the chat path")
            #expect(script.chats.isEmpty, "\(caughtUp): cancelled, not the chat path")
        }
    }

    /// A fallback window that existed at `take` takes its own baseline when it becomes the target;
    /// one created after `take` counts from zero.
    @Test func preExistingFallbackWindowWithEarlierActionsOpensWhilePostTapWindowCancels() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            script.caughtUp = nil
            script.heldAnswer = caughtUp
            let fallback = Window()
            fallback.isReadyForCommentMention = true
            fallback.mark = "fallback-tab"
            fallback.actions = 5
            var fallbackChats: [String?] = []
            fallback.onChat = { fallbackChats.append($0) }
            var tappedConnected = true
            script.openWindows = { [fallback] }
            script.windowForScene = { sceneID in
                let connected: Set<String> = tappedConnected ? ["scene-1", "scene-2"] : ["scene-2"]
                let candidates = [
                    CommentMentionRoute.WindowCandidate(
                        window: fallback, sceneID: "scene-2", isConnected: true,
                        isKeyWindow: true, isForegroundActive: true
                    ),
                ]
                return CommentMentionRoute.pickWindow(
                    candidates: candidates, connectedSceneIDs: connected,
                    sceneID: sceneID, recentSceneIDs: ["scene-2"]
                )
            }
            let route = CommentMentionRoute(script.environment())
            route.take(tap(), sceneID: "scene-1")
            try await eventually("\(caughtUp): catching up") { script.log == ["catchUp"] }
            // So a tap-time baseline would fail.
            fallback.actions += 1
            tappedConnected = false
            script.gate.open()
            try await settled(route)
            if caughtUp {
                #expect(fallback.opened.count == 1)
                #expect(fallback.checks == [true])
                #expect(fallbackChats.isEmpty)
            } else {
                #expect(fallbackChats == [tap().conversationID])
                #expect(fallback.chatChecks == [true])
                #expect(fallback.opened.isEmpty)
            }

            let postTapScript = Script()
            postTapScript.caughtUp = nil
            postTapScript.heldAnswer = caughtUp
            let tapped = Window()
            tapped.isReadyForCommentMention = true
            tapped.actions = 2
            var postTapWindow: Window?
            var postTapChats: [String?] = []
            var firstConnected = true
            postTapScript.openWindows = {
                var list: [Window] = []
                if firstConnected { list.append(tapped) }
                if let postTapWindow { list.append(postTapWindow) }
                return list
            }
            postTapScript.windowForScene = { sceneID in
                var connected: Set<String> = []
                var candidates: [CommentMentionRoute.WindowCandidate<Window>] = []
                if firstConnected {
                    connected.insert("scene-1")
                    candidates.append(.init(
                        window: tapped, sceneID: "scene-1", isConnected: true,
                        isKeyWindow: true, isForegroundActive: true
                    ))
                }
                if let postTapWindow {
                    connected.insert("scene-3")
                    candidates.append(.init(
                        window: postTapWindow, sceneID: "scene-3", isConnected: true,
                        isKeyWindow: !firstConnected, isForegroundActive: true
                    ))
                }
                return CommentMentionRoute.pickWindow(
                    candidates: candidates, connectedSceneIDs: connected,
                    sceneID: sceneID, recentSceneIDs: firstConnected ? ["scene-1"] : ["scene-3"]
                )
            }
            let postTapRoute = CommentMentionRoute(postTapScript.environment())
            postTapRoute.take(tap(), sceneID: "scene-1")
            try await eventually("\(caughtUp): catching up (post-tap)") { postTapScript.log == ["catchUp"] }
            let created = Window()
            created.isReadyForCommentMention = true
            created.actions = 1
            created.onChat = { postTapChats.append($0) }
            postTapWindow = created
            firstConnected = false
            postTapScript.gate.open()
            try await settled(postTapRoute)
            #expect(created.opened.isEmpty, "\(caughtUp): post-tap window counts from zero")
            #expect(postTapChats.isEmpty, "\(caughtUp): cancelled, not the chat path")
        }
    }

    @Test func aTapWithASceneIDOpensInThatScenesWindow() async throws {
        let script = Script()
        let first = Window()
        first.isReadyForCommentMention = true
        let second = Window()
        second.isReadyForCommentMention = true
        script.window = first
        script.windowForScene = { sceneID in sceneID == "scene-2" ? second : first }
        let route = CommentMentionRoute(script.environment())
        route.take(tap(), sceneID: "scene-2")
        try await settled(route)
        #expect(second.opened.count == 1)
        #expect(first.opened.isEmpty)
        #expect(!script.requestedSceneIDs.isEmpty && script.requestedSceneIDs.allSatisfy { $0 == "scene-2" })
    }

    @Test func aChatPathKeepsTheTapsSceneID() async throws {
        let script = Script()
        let first = Window()
        first.isReadyForCommentMention = true
        let second = Window()
        second.isReadyForCommentMention = true
        var firstChats: [String?] = []
        var secondChats: [String?] = []
        script.window = first
        first.onChat = { firstChats.append($0) }
        second.onChat = { secondChats.append($0) }
        script.windowForScene = { sceneID in sceneID == "scene-2" ? second : first }
        script.caughtUp = false
        let route = CommentMentionRoute(script.environment())
        route.take(tap(), sceneID: "scene-2")
        try await settled(route)
        #expect(secondChats == [tap().conversationID])
        #expect(firstChats.isEmpty)
        #expect(script.chats.isEmpty)
        #expect(!script.requestedSceneIDs.isEmpty && script.requestedSceneIDs.allSatisfy { $0 == "scene-2" })
    }

    @Test func aTapWithoutASceneIDPassesNil() async throws {
        let script = Script()
        script.window?.isReadyForCommentMention = true
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(script.window?.opened.count == 1)
        #expect(!script.requestedSceneIDs.isEmpty && script.requestedSceneIDs.allSatisfy { $0 == nil })
    }

    // MARK: Pane gate

    @Test func routeCapturesTapTimePaneTicketForCommentAndChatOpens() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            script.caughtUp = nil
            script.heldAnswer = caughtUp
            let tapTicket = window.paneGate.ticket()

            let route = CommentMentionRoute(script.environment())
            route.take(tap())
            try await eventually("\(caughtUp): catching up") { script.log == ["catchUp"] }

            // Invalidates the tap-time ticket.
            window.paneGate.request()
            script.gate.open()
            try await settled(route)

            if caughtUp {
                let cause = try #require(window.openedCauses.first)
                if case .late(let ticket, let door) = cause {
                    #expect(ticket == tapTicket)
                    #expect(!window.paneGate.isCurrent(ticket))
                    #expect("\(door)" == "commentMention")
                } else {
                    Issue.record("expected .late cause for comment open")
                }
            } else {
                let cause = try #require(window.chatCauses.first)
                if case .late(let ticket, let door) = cause {
                    #expect(ticket == tapTicket)
                    #expect(!window.paneGate.isCurrent(ticket))
                    #expect("\(door)" == "commentMention.chat")
                } else {
                    Issue.record("expected .late cause for chat open")
                }
            }
        }
    }

    @Test func fallbackWindowReceivesItsOwnTapTimePaneTicket() async throws {
        for caughtUp in [true, false] {
            let script = Script()
            script.caughtUp = nil
            script.heldAnswer = caughtUp
            let tapped = Window()
            tapped.isReadyForCommentMention = true
            let fallback = Window()
            fallback.isReadyForCommentMention = true
            fallback.paneGate.request()
            let fallbackTapTicket = fallback.paneGate.ticket()
            var fallbackChats: [String?] = []
            fallback.onChat = { fallbackChats.append($0) }
            var tappedConnected = true
            script.openWindows = { tappedConnected ? [tapped, fallback] : [fallback] }
            script.windowForScene = { sceneID in
                let connected: Set<String> = tappedConnected ? ["scene-1", "scene-2"] : ["scene-2"]
                let candidates = [
                    CommentMentionRoute.WindowCandidate(
                        window: tapped, sceneID: "scene-1", isConnected: tappedConnected,
                        isKeyWindow: true, isForegroundActive: true
                    ),
                    CommentMentionRoute.WindowCandidate(
                        window: fallback, sceneID: "scene-2", isConnected: true,
                        isKeyWindow: false, isForegroundActive: true
                    ),
                ]
                return CommentMentionRoute.pickWindow(
                    candidates: candidates, connectedSceneIDs: connected,
                    sceneID: sceneID, recentSceneIDs: ["scene-2"]
                )
            }

            let route = CommentMentionRoute(script.environment())
            route.take(tap(), sceneID: "scene-1")
            try await eventually("\(caughtUp): catching up") { script.log == ["catchUp"] }

            fallback.paneGate.request()
            tappedConnected = false
            script.gate.open()
            try await settled(route)

            if caughtUp {
                let cause = try #require(fallback.openedCauses.first)
                if case .late(let ticket, let door) = cause {
                    #expect(ticket == fallbackTapTicket)
                    #expect(!fallback.paneGate.isCurrent(ticket))
                    #expect("\(door)" == "commentMention")
                } else {
                    Issue.record("expected .late cause for fallback comment open")
                }
            } else {
                #expect(fallbackChats == [tap().conversationID])
                let cause = try #require(fallback.chatCauses.first)
                if case .late(let ticket, let door) = cause {
                    #expect(ticket == fallbackTapTicket)
                    #expect(!fallback.paneGate.isCurrent(ticket))
                    #expect("\(door)" == "commentMention.chat")
                } else {
                    Issue.record("expected .late cause for fallback chat open")
                }
            }
        }
    }
}
#endif
