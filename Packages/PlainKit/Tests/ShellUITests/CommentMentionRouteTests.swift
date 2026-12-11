#if canImport(UIKit)
import Foundation
import Messages
import MessagesCore
@testable import ShellUI
import Testing
import UIKit

/// A mention row's tap (docs/research/comment-mentions-design.md §3): the pending route, on a
/// scripted account, catch-up, store and window. Each test names its §6 edge-case rows.
@MainActor @Suite(.serialized) struct CommentMentionRouteTests {
    static let account = "00000000-0000-7000-8000-00000000000a"
    static let host = "nytimes.com"
    static let comment = UUID(uuidString: "00000000-0000-7000-8000-0000000000cc")!
    static let page = URL(string: "https://www.nytimes.com/2026/12/10/climate/story.html")!

    /// Holds whoever waits until opened.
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

    /// The window: ready or not, what the person is doing, what it opened.
    @MainActor final class Window: CommentMentionWindow {
        var isReadyForCommentMention = false
        var mark = "tab 1"
        /// How many times the route read what the person is doing (each mark it takes).
        private(set) var marksRead = 0
        var commentMentionMark: AnyHashable {
            marksRead += 1
            return mark
        }
        /// What the person started in the window (a tap, a key, Back, a link they followed).
        var actions = 0
        var commentMentionActions: Int { actions }
        var opened: [CommentMentionTarget] = []
        /// What the check in the opening turn said.
        var checks: [Bool] = []
        /// The opening turn waits (a sheet giving way) until `runDeferred`.
        var defers = false
        private(set) var deferred: [@MainActor () -> Void] = []

        func openCommentMention(
            _ target: CommentMentionTarget, check: @escaping @MainActor () -> Bool, otherwise: @escaping @MainActor () -> Void,
            signpost: CommentMentionSignpost
        ) {
            let turn: @MainActor () -> Void = { [unowned self] in
                let valid = check()
                checks.append(valid)
                guard valid else { return otherwise() }
                opened.append(target)
                signpost.end("found")
            }
            if defers { deferred.append(turn) } else { turn() }
        }

        /// The sheet has gone: each waiting opening turn runs.
        func runDeferred() {
            let turns = deferred
            deferred = []
            for turn in turns { turn() }
        }
    }

    /// The account, the catch-up and the store, scripted, with what was asked in order.
    @MainActor final class Script {
        var account: CommentMentionRoute.Environment.Account = .ready(CommentMentionRouteTests.account)
        /// What the catch-up answers; nil holds it at `gate`.
        var caughtUp: Bool? = true
        let gate = Gate()
        /// What a catch-up held at `gate` answers once it opens.
        var heldAnswer = false
        /// When set before `environment()`, the catch-up's wait runs out only once this opens.
        var deadline: Gate?
        /// The card is stored only once a catch-up ran (a tap before the message arrived).
        var storedAfterCatchUp = false
        var stored = true
        var valid = true
        /// How many times the tap's chat changed (an unsend, a delete).
        var changes = 0
        var window: Window? = Window()
        var log: [String] = []
        var chats: [String] = []
        /// Steps the route's waits took: a wait seen going round is a wait that held.
        var polls = 0
        var onCatchUp: (() -> Void)?

        func environment(accountWait: Duration = .seconds(5), catchUpWait: Duration = .seconds(5)) -> CommentMentionRoute.Environment {
            var environment = CommentMentionRoute.Environment(
                account: { [unowned self] in account },
                catchUp: { [unowned self] in
                    log.append("catchUp")
                    onCatchUp?()
                    if storedAfterCatchUp { stored = true }
                    if let caughtUp { return caughtUp }
                    await gate.wait()
                    return heldAnswer
                },
                target: { [unowned self] tap in
                    log.append("target")
                    return stored ? CommentMentionTarget(host: tap.host, comment: tap.comment, page: CommentMentionRouteTests.page) : nil
                },
                stillValid: { [unowned self] _ in valid },
                window: { [unowned self] in window },
                openChat: { [unowned self] tap in chats.append(tap.conversationID) },
                changes: { [unowned self] _ in changes },
                accountWait: accountWait, catchUpWait: catchUpWait,
                poll: { [unowned self] in
                    polls += 1
                    // A poll's interval inside the route's bounded waits.
                    try? await Task.sleep(for: .milliseconds(5))
                }
            )
            // The catch-up's wait runs out when the test says, not on a clock.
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

    /// Waits until the route has ended.
    private func settled(_ route: CommentMentionRoute) async throws {
        try await eventually("the route ends") { !route.isPending }
    }

    /// Waits for `condition` (the deadline guards against a hang; it is never a measurement).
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
        // Nothing is read before the account has loaded: the route goes round its wait.
        try await eventually("waiting for the account") { script.polls >= 3 }
        #expect(script.log.isEmpty)
        script.account = .ready(Self.account.uppercased())
        try await eventually("the card is looked up") { script.log == ["catchUp", "target"] }
        // The saved tabs are not in yet: the route waits, with no deadline.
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
        // A second tap: a catch-up of its own, before its look-up, whatever the first read.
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
        // Unsent, hidden, under Hide Media, blocked, or never arrived: no stored mention card.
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
        // The look-up passes; the opening turn's check does not (a block lands in between).
        script.valid = true
        script.onCatchUp = { [unowned script] in script.valid = true }
        route.take(tap())
        try await settled(route)
        #expect(window.opened.count == 1)
        script.onCatchUp = { [unowned script] in script.valid = false }
        route.take(tap())
        try await settled(route)
        #expect(window.opened.count == 1)
        #expect(script.chats.count == 1)
    }

    /// Review C1 item 3: the card was checked only before the wait; an unsend while the route
    /// waited for the window still opened the page. The card is looked up again.
    @Test func test28_c1_3_anUnsendWhileWaitingForTheWindowTakesTheChatPath() async throws {
        let script = Script()
        let window = try #require(script.window)
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await eventually("waiting for the window") { script.log == ["catchUp", "target"] }
        // The unsend lands: the chat changed and the card is gone.
        script.changes += 1
        script.stored = false
        window.isReadyForCommentMention = true
        try await settled(route)
        #expect(script.log == ["catchUp", "target", "target"])
        #expect(window.opened.isEmpty)
        #expect(script.chats.count == 1)
        // A change that leaves the card (another message): looked up again, then opened.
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

    /// Review C1 item 3: an unsend while a sheet gives way, before the opening turn.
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

    /// Review C1 item 5: once handed to the window the route could no longer be cancelled.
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
        // A newer tap while the first waits for its turn: only the newer one opens.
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
        script.onCatchUp = { [unowned window] in window.mark = "tab 2" }
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty)
    }

    /// Codex code round 3, item 2: following a link or going Back in the same tab during the
    /// catch-up left the window's mark as it was, and the route took the screen from them.
    @Test func test31e_c3_2_aNavigationInTheSameTabDuringTheCatchUpWins() async throws {
        let script = Script()
        let window = try #require(script.window)
        window.isReadyForCommentMention = true
        // Same tab, no switcher, no address field: only what the person started moves.
        script.onCatchUp = { [unowned window] in window.actions += 1 }
        let route = CommentMentionRoute(script.environment())
        route.take(tap())
        try await settled(route)
        #expect(window.opened.isEmpty)
        #expect(script.chats.isEmpty, "cancelled, not the chat path")
    }

    /// Codex code round 4, item 2: the person starts something during the catch-up, and the
    /// catch-up then fails, runs past its wait, or finds no card. Theirs still wins: no chat path.
    @Test func test31e_c4_2_somethingStartedDuringTheCatchUpWinsOverEveryChatPath() async throws {
        for outcome in ["failed", "past the wait", "no card", "another tab"] {
            let script = Script()
            let window = try #require(script.window)
            window.isReadyForCommentMention = true
            script.onCatchUp = { [unowned window] in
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

    /// The same outcomes with nothing started: the chat path, as before.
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

    /// Codex code round 5, item 3: a cold tap took its mark only once the window was ready after
    /// the catch-up, so something the person started in the restored window during the catch-up
    /// became the route's baseline: a catch-up that succeeded opened the comment over it, one that
    /// failed or ran past its wait took the chat path. The mark is the window's first ready turn.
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

    /// The same for a window that came up while the account was still loading, then a catch-up
    /// that ran past its wait.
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

    /// With nothing started after the window came up, a cold tap opens the comment, or takes the
    /// chat path on a failed catch-up, as before.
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

    /// Codex code round 3, item 2: something the person starts while a sheet gives way, before
    /// the opening turn, wins too.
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

    /// Codex code round 3, item 3: a sign-out while the route waited for the window took the
    /// chat path; after the account step it cancels.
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

    /// Codex code round 3, item 3: an account switch while a sheet gives way took the chat path
    /// through `otherwise`; it cancels.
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
        script.onCatchUp = { [unowned script] in script.account = .elsewhere }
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

    // MARK: The live checks

    @Test func theAccountStatesMapAsTheDesignSays() {
        typealias E = CommentMentionRoute.Environment
        #expect(E.account(of: .loading) == .loading)
        #expect(E.account(of: .signedOut) == .elsewhere)
        #expect(E.account(of: .banned) == .elsewhere)
        #expect(E.account(of: .signInAgain) == .elsewhere)
    }
}
#endif
