#if canImport(UIKit)
import BrowserCore
import Foundation
import Messages
import MessagesCore
import os
import PerfSignposts
import UIKit

/// The window a mention row's tap opens in (`BrowserViewController`; a fake in the tests).
@MainActor public protocol CommentMentionWindow: AnyObject {
    /// Launch is done, the saved tabs are in and the window is on screen: the route may run.
    var isReadyForCommentMention: Bool { get }
    /// What the person is doing in the window (the tab on screen, the switcher, the address
    /// field). A change after the tap (on a cold tap, after the window's first ready turn) means
    /// they started something else: the route is dropped.
    var commentMentionMark: AnyHashable { get }
    /// How many things the person has started in the window: a tap or a press anywhere in it, a
    /// key, Back or Forward, a link or form they followed. Any change after the tap, up to and
    /// through the turn that opens the tab (a sheet giving way included), drops the route.
    var commentMentionActions: Int { get }
    /// Opens the comment: whatever covers the window gives way, then a regular tab on `target`'s
    /// page with the sheet at the comment. `check` runs again in the turn that opens the tab;
    /// false runs `otherwise` (the chat path, or nothing for a route cancelled meanwhile).
    func openCommentMention(
        _ target: CommentMentionTarget, check: @escaping @MainActor () -> Bool, otherwise: @escaping @MainActor () -> Void,
        signpost: CommentMentionSignpost
    )
}

/// `comments.mention.open`, from the tap until the comment is on screen (design §5): ended once,
/// with where the tap went.
@MainActor public final class CommentMentionSignpost {
    private var state: OSSignpostIntervalState?

    public init(source: String) {
        let signposter = Signposts.signposter
        state = signposter.beginInterval(Signposts.commentsMentionOpen, id: signposter.makeSignpostID(), "\(source, privacy: .public)")
    }

    /// `found`, `gone`, `off`, `failed`, `chat` or `cancelled`.
    public func end(_ outcome: String) {
        guard let state else { return }
        self.state = nil
        Signposts.signposter.endInterval(Signposts.commentsMentionOpen, state, "\(outcome, privacy: .public)")
    }

    public var isEnded: Bool { state == nil }
}

/// A tap on a mention row (docs/research/comment-mentions-design.md §3): the pending route.
///
/// It holds ids only, and a newer tap replaces it. The account comes first: once its state has
/// loaded, a signed-out phone or another account than the row's takes the chat path, with no
/// catch-up. Then a fresh catch-up made after the tap (`NotificationChoices.openWait`; past it,
/// or on a failure, the outcome is unknown and the chat path runs). The stored card is looked up
/// (`MessagesService.commentMentionTarget`); missing or no longer a mention card this account may
/// open: the chat path. Then it waits, with no deadline, for the window, and opens there; the
/// check runs once more in the turn that opens the tab. A sign-out or an account switch after the
/// account step cancels the route, as do Plain going to the background, the person starting
/// something else in the window first and a newer tap, up to and through the turn that opens the
/// tab: a cancelled route opens nothing and takes no chat path. The card is looked up at a known count
/// of its chat's changes; a change before the opening turn (an unsend, a delete) looks it up
/// again, and the opening turn requires the count unchanged.
@MainActor public final class CommentMentionRoute {
    /// What the route reads and does; `live(…)` in the app, a fake in the tests.
    public struct Environment {
        public enum Account: Equatable, Sendable {
            /// Not read yet, or this device still setting up: wait.
            case loading
            /// Ready, with this account id.
            case ready(String)
            /// Signed out, banned, a session that ended: the chat path (Messages or the Passport).
            case elsewhere
        }

        public var account: @MainActor () -> Account
        public var catchUp: @MainActor () async -> Bool
        public var target: @MainActor (CommentMentionTap) async -> CommentMentionTarget?
        /// The check again, synchronously, from what the service has published.
        public var stillValid: @MainActor (CommentMentionTap) -> Bool
        /// How many times the tap's chat changed so far (`MessagesService.messageChangeCount`).
        public var changes: @MainActor (CommentMentionTap) -> Int
        /// The front window, when there is one.
        public var window: @MainActor () -> (any CommentMentionWindow)?
        /// The chat path: the chat, else Messages, or the Passport. Never leaves the private side.
        public var openChat: @MainActor (CommentMentionTap) -> Void
        public var accountWait: Duration
        public var catchUpWait: Duration
        /// Returns once the time given has passed: the catch-up's wait.
        public var wait: @MainActor (Duration) async -> Void
        /// One step of a wait (the account loading, the window coming).
        public var poll: @MainActor () async -> Void

        public init(
            account: @escaping @MainActor () -> Account, catchUp: @escaping @MainActor () async -> Bool,
            target: @escaping @MainActor (CommentMentionTap) async -> CommentMentionTarget?,
            stillValid: @escaping @MainActor (CommentMentionTap) -> Bool, window: @escaping @MainActor () -> (any CommentMentionWindow)?,
            openChat: @escaping @MainActor (CommentMentionTap) -> Void, changes: @escaping @MainActor (CommentMentionTap) -> Int = { _ in 0 },
            accountWait: Duration = .seconds(NotificationChoices.openWait), catchUpWait: Duration = .seconds(NotificationChoices.openWait),
            wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
            poll: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(100)) }
        ) {
            self.account = account
            self.catchUp = catchUp
            self.target = target
            self.stillValid = stillValid
            self.changes = changes
            self.window = window
            self.openChat = openChat
            self.accountWait = accountWait
            self.catchUpWait = catchUpWait
            self.wait = wait
            self.poll = poll
        }
    }

    private let environment: Environment
    private var task: Task<Void, Never>?
    /// The route `task` runs, so an older one never clears a newer one's handle.
    private var generation = 0
    private var signpost: CommentMentionSignpost?
    /// The route handed to the window and not yet opened (or sent down the chat path) there: a
    /// cancel before its opening turn ends it, and that turn then does nothing.
    private var handed: (generation: Int, signpost: CommentMentionSignpost)?
    private var backgroundObserver: (any NSObjectProtocol)?

    public init(_ environment: Environment) {
        self.environment = environment
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    isolated deinit {
        task?.cancel()
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }

    /// A route is waiting (for the account, the catch-up, the window or its opening turn).
    public var isPending: Bool { task != nil || handed != nil }

    /// A mention row was tapped: this route replaces any other.
    public func take(_ tap: CommentMentionTap) {
        cancel()
        let signpost = CommentMentionSignpost(source: "notification")
        self.signpost = signpost
        // What the person was doing at the tap, when the window is already up (a warm tap).
        let mark = environment.window().flatMap { $0.isReadyForCommentMention ? Mark($0) : nil }
        generation += 1
        let generation = generation
        task = Task { [weak self] in
            await self?.run(tap, mark: mark, signpost: signpost, generation: generation)
            if let self, self.generation == generation { self.task = nil }
        }
    }

    /// Plain went to the background, or the person did something else first: nothing opens,
    /// even once handed to the window.
    public func cancel() {
        task?.cancel()
        task = nil
        signpost?.end("cancelled")
        signpost = nil
        handed?.signpost.end("cancelled")
        handed = nil
    }

    /// What the person was doing in the window, and how many things they had started there.
    private struct Mark: Equatable {
        let state: AnyHashable
        let actions: Int

        init(_ window: any CommentMentionWindow) {
            state = window.commentMentionMark
            actions = window.commentMentionActions
        }
    }

    /// The route's mark: taken at the tap on a warm tap, else in the window's first ready turn,
    /// once. Every path that opens something (the comment or the chat) compares with it.
    @MainActor private final class Baseline {
        private(set) var mark: Mark?

        init(_ mark: Mark?) { self.mark = mark }

        /// Takes the mark if none was taken yet and `window` is ready.
        func take(_ window: (any CommentMentionWindow)?) {
            guard mark == nil, let window, window.isReadyForCommentMention else { return }
            mark = Mark(window)
        }

        /// The person started something in the front window since the mark.
        func started(in window: (any CommentMentionWindow)?) -> Bool {
            guard let mark, let window else { return false }
            return Mark(window) != mark
        }
    }

    private func run(_ tap: CommentMentionTap, mark: Mark?, signpost: CommentMentionSignpost, generation: Int) async {
        let environment = environment
        let chat: @MainActor () -> Void = {
            signpost.end("chat")
            environment.openChat(tap)
        }
        // What the person was doing in the window: from the tap on a warm tap, from the window's
        // first ready turn on a cold one. A cold tap watches for that turn while it waits for the
        // account, the catch-up and the card, so what the person starts in a window that came up
        // meanwhile is never taken as where they were (Codex code round 5, item 3).
        let baseline = Baseline(mark)
        let watch: Task<Void, Never>? = baseline.mark != nil ? nil : Task { [environment] in
            while !Task.isCancelled {
                baseline.take(environment.window())
                if baseline.mark != nil { return }
                await environment.poll()
            }
        }
        defer { watch?.cancel() }
        // The chat path, unless the person started something else in the window since the mark:
        // theirs wins, and the route ends with nothing opened, the chat path included (design §3;
        // Codex code round 4, item 2).
        func fallBack() {
            if baseline.started(in: environment.window()) { return signpost.end("cancelled") }
            chat()
        }
        // 1. The account, before anything is read for this tap.
        let deadline = ContinuousClock.now + environment.accountWait
        while true {
            switch environment.account() {
            case .loading:
                guard ContinuousClock.now < deadline else { return fallBack() }
                await environment.poll()
                if Task.isCancelled { return }
                continue
            case .ready(let id) where Self.same(id, tap.accountID):
                break
            case .ready, .elsewhere:
                return fallBack()
            }
            break
        }
        // 2. A catch-up made after the tap; past the wait or failed: unknown.
        let caughtUp = await Self.within(environment.catchUpWait, wait: environment.wait, environment.catchUp)
        guard !Task.isCancelled else { return }
        guard sameAccount(tap) else { return signpost.end("cancelled") }
        guard caughtUp else { return fallBack() }
        // 3. The stored card, still a mention card this account may open, looked up at a known
        // count of its chat's changes.
        var checkedAt = environment.changes(tap)
        guard var target = await environment.target(tap) else {
            guard !Task.isCancelled else { return }
            guard sameAccount(tap) else { return signpost.end("cancelled") }
            return fallBack()
        }
        guard !Task.isCancelled else { return }
        guard sameAccount(tap) else { return signpost.end("cancelled") }
        guard target.host == tap.host, target.comment == tap.comment else { return fallBack() }
        // 4. The window, with no deadline (a cold launch's saved tabs, a slow first frame). A
        // sign-out or an account switch meanwhile cancels the route.
        var window: (any CommentMentionWindow)?
        while true {
            if let front = environment.window(), front.isReadyForCommentMention {
                window = front
                break
            }
            await environment.poll()
            if Task.isCancelled { return }
            guard sameAccount(tap) else { return signpost.end("cancelled") }
        }
        guard let window else { return }
        baseline.take(window)
        let held = baseline.mark ?? Mark(window)
        // The chat changed while the route waited (an unsend, a delete): the card is looked up
        // again (a chat that keeps changing: the chat path).
        var lookups = 0
        while environment.changes(tap) != checkedAt {
            lookups += 1
            guard lookups <= FixedChoices.commentMentionRelookups else { return fallBack() }
            checkedAt = environment.changes(tap)
            let again = await environment.target(tap)
            guard !Task.isCancelled else { return }
            guard sameAccount(tap) else { return signpost.end("cancelled") }
            guard let again, again.host == tap.host, again.comment == tap.comment else { return fallBack() }
            target = again
        }
        // The person started something else meanwhile: theirs wins. An account change cancels
        // too; only a card that no longer passes takes the chat path.
        guard Mark(window) == held, sameAccount(tap) else { return signpost.end("cancelled") }
        guard environment.stillValid(tap) else { return fallBack() }
        // Handed over: the window ends the signpost once the comment is on screen. Until that
        // turn the route is still this one's: a cancel meanwhile makes the turn do nothing.
        self.signpost = nil
        handed = (generation, signpost)
        let changedAt = checkedAt
        window.openCommentMention(
            target,
            check: { [weak self, weak window, environment] in
                guard let self, self.handed?.generation == generation else { return false }
                // Something the person started while a sheet gave way, or an account change:
                // cancelled, so `otherwise` does nothing (not even the chat path). The window's
                // state is left out here: the route's own dismissal may change it.
                guard let window, window.commentMentionActions == held.actions, Self.accountMatches(environment, tap) else {
                    self.handed?.signpost.end("cancelled")
                    self.handed = nil
                    return false
                }
                // The full check (design §3 step 3): the chat and the card as published, and the
                // card's chat unchanged since it was looked up.
                guard environment.stillValid(tap), environment.changes(tap) == changedAt else { return false }
                self.handed = nil
                return true
            },
            otherwise: { [weak self] in
                // Cancelled meanwhile: nothing, not even the chat path.
                guard let self, self.handed?.generation == generation else { return }
                self.handed = nil
                chat()
            },
            signpost: signpost
        )
    }

    private func sameAccount(_ tap: CommentMentionTap) -> Bool { Self.accountMatches(environment, tap) }

    private static func accountMatches(_ environment: Environment, _ tap: CommentMentionTap) -> Bool {
        if case .ready(let id) = environment.account() { return same(id, tap.accountID) }
        return false
    }

    static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    /// `work`'s answer, or false once `limit` has passed (the work goes on, unheard).
    static func within(
        _ limit: Duration, wait: @escaping @MainActor (Duration) async -> Void, _ work: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let race = Race()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                race.start(continuation)
                race.add(Task { @MainActor in race.finish(await work()) })
                race.add(Task { @MainActor in
                    await wait(limit)
                    race.finish(false)
                })
            }
        } onCancel: {
            Task { @MainActor in race.finish(false) }
        }
    }

    /// The first of the work and the deadline to answer.
    @MainActor private final class Race {
        private var continuation: CheckedContinuation<Bool, Never>?
        private var tasks: [Task<Void, Never>] = []
        private var answer: Bool?

        func start(_ continuation: CheckedContinuation<Bool, Never>) {
            if let answer { return continuation.resume(returning: answer) }
            self.continuation = continuation
        }

        func add(_ task: Task<Void, Never>) {
            if answer != nil { task.cancel() } else { tasks.append(task) }
        }

        func finish(_ value: Bool) {
            guard answer == nil else { return }
            answer = value
            continuation?.resume(returning: value)
            continuation = nil
            for task in tasks { task.cancel() }
            tasks = []
        }
    }
}

extension CommentMentionRoute.Environment {
    /// The app's: Messages' service for the account, the catch-up and the stored card; the front
    /// window; the chat path the app's notification taps take.
    public static func live(
        service: MessagesService, window: @escaping @MainActor () -> (any CommentMentionWindow)?,
        openChat: @escaping @MainActor (CommentMentionTap) -> Void
    ) -> Self {
        Self(
            account: { Self.account(of: service.account) },
            catchUp: { await service.catchUpForCommentMention() },
            target: { await service.commentMentionTarget(for: $0) },
            stillValid: { Self.stillValid($0, in: service) },
            window: window, openChat: openChat, changes: { service.messageChangeCount(for: $0.conversationID) }
        )
    }

    static func account(of state: MessagesAccountState) -> Account {
        switch state {
        case .loading, .settingUp: .loading
        case .ready(let account): .ready(account.id)
        case .signedOut, .needsHandle, .signInAgain, .updateRequired, .banned: .elsewhere
        }
    }

    /// The check again from what the service has published (design §3 step 3, "again in the
    /// opening turn"): the same account; the DM still in the list, accepted, not waiting for an
    /// accept; its peer not blocked; no Hide Media on it and the card not hidden, as stored or
    /// as just set here.
    static func stillValid(_ tap: CommentMentionTap, in service: MessagesService) -> Bool {
        guard case .ready(let account) = service.account, CommentMentionRoute.same(account.id, tap.accountID) else { return false }
        let id = tap.conversationID.lowercased()
        guard let chat = service.conversations.first(where: { $0.id.lowercased() == id }), chat.kind == .dm, !chat.isWaitingForAccept,
              let peer = chat.peer, !peer.isBlocked, !service.blockedAccountIDs.contains(where: { CommentMentionRoute.same($0, peer.id) }),
              !chat.hidesMedia, service.hidesMediaAhead.first(where: { $0.key.lowercased() == id })?.value != true
        else { return false }
        let message = tap.messageID.lowercased()
        if chat.hiddenMessageIDs.contains(where: { $0.lowercased() == message }) { return false }
        if service.hiddenAhead.first(where: { $0.key.lowercased() == message })?.value.hidden == true { return false }
        return true
    }
}

// MARK: UI tests (Debug builds)

#if DEBUG
extension CommentMentionRoute {
    /// `-PlainTestCommentMentionTap <host>/<comment id> <page>`: a mention row's tap made up for
    /// the UI tests, with a route whose account, catch-up and stored card are the arguments'
    /// (the fixtures' Messages has no stored cards). With `-PlainTestCommentMentionTapLater` the
    /// tap comes when the test posts the Darwin notification `testTapNotification`; without it,
    /// at launch, before any window (a cold start).
    public static var testTap: (tap: CommentMentionTap, target: CommentMentionTarget)? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainTestCommentMentionTap"), index + 2 < arguments.count,
              let named = CommentMentionTarget.parse(routeKey: arguments[index + 1]) else { return nil }
        let account = "00000000-0000-7000-8000-000000000001"
        let tap = CommentMentionTap(
            accountID: account, conversationID: "00000000-0000-7000-8000-0000000000c1", messageID: "00000000-0000-7000-8000-0000000000d1",
            host: named.host, comment: named.comment
        )
        return (tap, CommentMentionTarget(host: named.host, comment: named.comment, page: URL(string: arguments[index + 2])))
    }

    public static var testTapComesLater: Bool { ProcessInfo.processInfo.arguments.contains("-PlainTestCommentMentionTapLater") }

    public static let testTapNotification = "dev.plain.test.commentMentionTap"

    /// The route for `testTap`: every check passes; the chat path opens Messages.
    public static func testEnvironment(
        target: CommentMentionTarget, window: @escaping @MainActor () -> (any CommentMentionWindow)?,
        openChat: @escaping @MainActor (CommentMentionTap) -> Void
    ) -> Environment {
        Environment(
            account: { .ready("00000000-0000-7000-8000-000000000001") }, catchUp: { true }, target: { _ in target },
            stillValid: { _ in true }, window: window, openChat: openChat
        )
    }
}
#endif
#endif
