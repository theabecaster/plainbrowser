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
    /// Runs `body` in the turn the window next becomes ready, or at once. A cold tap takes its mark there, so nothing the person
    /// starts in the ready window can become the route's baseline.
    func whenReadyForCommentMention(_ body: @escaping @MainActor () -> Void)
    /// What the person is doing in the window (the tab on screen, the switcher, the address field). A change after the tap (on a
    /// cold tap, after the window's ready turn) drops the route.
    var commentMentionMark: AnyHashable { get }
    /// How many things the person has started in the window since it was made. Any change after the tap, up to and through the
    /// turn that opens the tab or the chat, drops the route.
    var commentMentionActions: Int { get }
    /// The window's side-pane intent ticket, captured at the tap (or when a window created after it first appears).
    func sidePaneTicket() -> IntentGate.Ticket
    /// Opens the comment once whatever covers the window has given way. `check` runs again in the turn that opens the tab; false
    /// runs `otherwise`.
    func openCommentMention(
        _ target: CommentMentionTarget, check: @escaping @MainActor () -> Bool, otherwise: @escaping @MainActor () -> Void,
        signpost: CommentMentionSignpost, cause: PaneCause
    )
    /// The chat path: opens the chat (`conversationID`), else Messages. `check` runs again in the turn that opens it; false opens
    /// nothing.
    func openCommentMentionChat(conversationID: String?, check: @escaping @MainActor () -> Bool, cause: PaneCause)
}

/// `comments.mention.open`, from the tap until the comment is on screen: ended once, with where the tap went.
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

/// A tap on a mention row: the pending route. It holds ids only, and a newer tap replaces it.
///
/// 1. The account: a signed-out phone or another account than the row's takes the chat path, with no catch-up.
/// 2. A fresh catch-up made after the tap; past its wait, or on a failure, the chat path.
/// 3. The stored card; missing or not a mention card this account may open: the chat path. It is looked up at a known count
///    of its chat's changes, and the opening turn requires the count unchanged.
/// 4. The window, with no deadline. The check runs once more in the turn that opens the tab.
///
/// A sign-out or an account switch after step 1 cancels the route, as do Plain going to the background, the person starting
/// something else in the window first and a newer tap: it then opens nothing and takes no chat path. The chat path waits
/// under the same checks.
/// unchanged.
@MainActor public final class CommentMentionRoute {
    public struct Environment {
        public enum Account: Equatable, Sendable {
            /// Not read yet, or this device still setting up: wait.
            case loading
            /// Ready, with this account id.
            case ready(String)
            /// Signed out, banned, a session that ended: the chat path (Messages or the Passport).
            case elsewhere
        }

        /// Where the tap's chat is in the account's lists, for the chat path.
        public enum ChatPlace: Equatable, Sendable {
            /// In neither list yet (a push ahead of the store): the chat path waits for it.
            case missing
            /// In the chats: the chat path opens it.
            case chats
            /// In the requests: the chat path opens Messages.
            case requests
        }

        public var account: @MainActor () -> Account
        public var catchUp: @MainActor () async -> Bool
        public var target: @MainActor (CommentMentionTap) async -> CommentMentionTarget?
        /// The check again, synchronously, from what the service has published.
        public var stillValid: @MainActor (CommentMentionTap) -> Bool
        public var changes: @MainActor (CommentMentionTap) -> Int
        /// The window for a tap: the tapped scene's (`sceneID`), else the front window.
        public var window: @MainActor (String?) -> (any CommentMentionWindow)?
        /// All open browser windows, read at `take`, to tell them apart from windows created after the tap.
        public var windows: @MainActor () -> [any CommentMentionWindow]
        public var chatPlace: @MainActor (CommentMentionTap) -> ChatPlace
        public var accountWait: Duration
        public var catchUpWait: Duration
        /// How long the chat path waits for the window and the chat before it opens what it can.
        public var chatWait: Duration
        public var wait: @MainActor (Duration) async -> Void
        public var poll: @MainActor () async -> Void

        public init(
            account: @escaping @MainActor () -> Account, catchUp: @escaping @MainActor () async -> Bool,
            target: @escaping @MainActor (CommentMentionTap) async -> CommentMentionTarget?,
            stillValid: @escaping @MainActor (CommentMentionTap) -> Bool,
            window: @escaping @MainActor (String?) -> (any CommentMentionWindow)?,
            windows: @escaping @MainActor () -> [any CommentMentionWindow] = { [] },
            chatPlace: @escaping @MainActor (CommentMentionTap) -> ChatPlace = { _ in .chats },
            changes: @escaping @MainActor (CommentMentionTap) -> Int = { _ in 0 },
            accountWait: Duration = .seconds(NotificationChoices.openWait), catchUpWait: Duration = .seconds(NotificationChoices.openWait),
            chatWait: Duration = .seconds(NotificationChoices.openWait),
            wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
            poll: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(100)) }
        ) {
            self.account = account
            self.catchUp = catchUp
            self.target = target
            self.stillValid = stillValid
            self.changes = changes
            self.window = window
            self.windows = windows
            self.chatPlace = chatPlace
            self.accountWait = accountWait
            self.catchUpWait = catchUpWait
            self.chatWait = chatWait
            self.wait = wait
            self.poll = poll
        }
    }

    private let environment: Environment
    private var task: Task<Void, Never>?
    /// Kept past a cancel so a test can await its end.
    private(set) var lastTask: Task<Void, Never>?
    /// Which `task` is the current one, so an earlier one never clears a later one's handle.
    private var taskRun = 0
    /// What a route handed to the window is its own only while this is current.
    private var generation = 0
    private var signpost: CommentMentionSignpost?
    /// The route handed to the window and not yet opened there: a cancel before its opening turn ends it.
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

    public var isPending: Bool { task != nil || handed != nil }

    public func take(_ tap: CommentMentionTap, sceneID: String? = nil) {
        cancel()
        let signpost = CommentMentionSignpost(source: "notification")
        self.signpost = signpost
        let baseline = Baseline(environment.window(sceneID), existing: environment.windows())
        generation += 1
        let generation = generation
        startTask { await $0.run(tap, sceneID: sceneID, baseline: baseline, signpost: signpost, generation: generation) }
    }

    private func startTask(_ work: @escaping @MainActor @Sendable (CommentMentionRoute) async -> Void) {
        taskRun += 1
        let run = taskRun
        // A task cancelled before its first turn still runs its body: such a route does nothing at all.
        // other-account tap went straight to the chat path).
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await work(self)
            if self.taskRun == run { self.task = nil }
        }
        self.task = task
        lastTask = task
    }

    /// Plain went to the background, or the person did something else first.
    public func cancel() {
        task?.cancel()
        task = nil
        signpost?.end("cancelled")
        signpost = nil
        handed?.signpost.end("cancelled")
        handed = nil
    }

    /// What the person had started by the tap, and what they were doing in the window. Every path that opens something compares
    /// with it at the moment it acts.
    ///
    /// The count is taken in the tap's turn, ready window or not; a window made after the tap counts from none. What they were
    /// doing is the window's at the tap on a warm tap; on a cold one it is taken in the window's ready turn, never at a later
    /// poll: the restore changes the tab on screen before that turn.
    @MainActor private final class Baseline {
        @MainActor private final class Entry {
            weak var window: (any CommentMentionWindow)?
            let actions: Int
            let ticket: IntentGate.Ticket
            var state: AnyHashable?
            var watched = false

            init(_ window: any CommentMentionWindow, actions: Int, ticket: IntentGate.Ticket) {
                self.window = window
                self.actions = actions
                self.ticket = ticket
                if window.isReadyForCommentMention { state = window.commentMentionMark }
            }
        }

        private struct WeakWindow {
            weak var window: (any CommentMentionWindow)?
            let ticket: IntentGate.Ticket
        }

        // By window identity: falling back after the tapped scene closes takes a fresh baseline from the new window.
        private var entries: [ObjectIdentifier: Entry] = [:]
        // Windows that existed at `take` keep their tap-time pane ticket and take their own action count.
        private var existingAtTap: [ObjectIdentifier: WeakWindow] = [:]

        init(_ window: (any CommentMentionWindow)?, existing: [any CommentMentionWindow]) {
            for candidate in existing {
                let id = ObjectIdentifier(candidate)
                if existingAtTap[id]?.window !== candidate {
                    existingAtTap[id] = WeakWindow(window: candidate, ticket: candidate.sidePaneTicket())
                }
            }
            if let window {
                let id = ObjectIdentifier(window)
                if existingAtTap[id]?.window !== window {
                    existingAtTap[id] = WeakWindow(window: window, ticket: window.sidePaneTicket())
                }
            }
            watch(window)
        }

        private func preexistingAtTap(_ window: any CommentMentionWindow) -> WeakWindow? {
            guard let entry = existingAtTap[ObjectIdentifier(window)], let tracked = entry.window, tracked === window else {
                return nil
            }
            return entry
        }

        /// Pre-existing windows take their own action count and tap-time pane ticket; windows created after the tap count from zero
        /// and take their ticket on first sight.
        private func entry(for window: any CommentMentionWindow) -> Entry {
            let id = ObjectIdentifier(window)
            if let existing = entries[id], let tracked = existing.window, tracked === window {
                return existing
            }
            entries = entries.filter { $0.value.window != nil }
            existingAtTap = existingAtTap.filter { $0.value.window != nil }
            let preexisting = preexistingAtTap(window)
            let actions = preexisting != nil ? window.commentMentionActions : 0
            let ticket = preexisting?.ticket ?? window.sidePaneTicket()
            let fresh = Entry(window, actions: actions, ticket: ticket)
            entries[id] = fresh
            attachReadyWatch(to: fresh, window: window)
            return fresh
        }

        /// Passed through the pane gate when the route opens there.
        func ticket(for window: any CommentMentionWindow) -> IntentGate.Ticket {
            entry(for: window).ticket
        }

        private func attachReadyWatch(to entry: Entry, window: any CommentMentionWindow) {
            guard entry.state == nil, !entry.watched else { return }
            entry.watched = true
            window.whenReadyForCommentMention { [weak entry, weak window] in
                guard let entry, let window, entry.state == nil else { return }
                entry.state = window.commentMentionMark
            }
        }

        func watch(_ window: (any CommentMentionWindow)?) {
            guard let window else { return }
            let entry = entry(for: window)
            attachReadyWatch(to: entry, window: window)
        }

        func settle(_ window: any CommentMentionWindow) {
            let entry = entry(for: window)
            attachReadyWatch(to: entry, window: window)
            if entry.state == nil { entry.state = window.commentMentionMark }
        }

        func started(in window: (any CommentMentionWindow)?) -> Bool {
            guard let window else { return false }
            let entry = entry(for: window)
            attachReadyWatch(to: entry, window: window)
            if window.commentMentionActions != entry.actions { return true }
            if let state = entry.state { return window.commentMentionMark != state }
            return false
        }

        func actionsMatch(in window: any CommentMentionWindow) -> Bool {
            window.commentMentionActions == entry(for: window).actions
        }
    }

    /// A chat path to take, and whether the route had passed the account step (then a sign-out or an account switch cancels it).
    private struct ChatPath {
        let tap: CommentMentionTap
        let sceneID: String?
        let baseline: Baseline
        let signpost: CommentMentionSignpost
        let generation: Int
        let bound: Bool
    }

    private func run(
        _ tap: CommentMentionTap, sceneID: String?, baseline: Baseline, signpost: CommentMentionSignpost, generation: Int
    ) async {
        let environment = environment
        // `bound`: past the account step.
        func fallBack(bound: Bool = true) async {
            await takeChatPath(ChatPath(tap: tap, sceneID: sceneID, baseline: baseline, signpost: signpost, generation: generation, bound: bound))
        }
        let deadline = ContinuousClock.now + environment.accountWait
        while true {
            switch environment.account() {
            case .loading:
                guard ContinuousClock.now < deadline else { return await fallBack(bound: false) }
                await environment.poll()
                if Task.isCancelled { return }
                baseline.watch(environment.window(sceneID))
                continue
            case .ready(let id) where Self.same(id, tap.accountID):
                break
            case .ready, .elsewhere:
                return await fallBack(bound: false)
            }
            break
        }
        // 2. A catch-up made after the tap.
        let caughtUp = await Self.within(environment.catchUpWait, wait: environment.wait, environment.catchUp)
        guard !Task.isCancelled else { return }
        guard sameAccount(tap) else { return signpost.end("cancelled") }
        guard caughtUp else { return await fallBack() }
        // 3. The stored card, looked up at a known count of its chat's changes.
        var checkedAt = environment.changes(tap)
        guard var target = await environment.target(tap) else {
            guard !Task.isCancelled else { return }
            guard sameAccount(tap) else { return signpost.end("cancelled") }
            return await fallBack()
        }
        guard !Task.isCancelled else { return }
        guard sameAccount(tap) else { return signpost.end("cancelled") }
        guard target.host == tap.host, target.comment == tap.comment else { return await fallBack() }
        // 4. The window, with no deadline. A sign-out or an account switch meanwhile cancels the route.
        var window: (any CommentMentionWindow)?
        while true {
            let front = environment.window(sceneID)
            baseline.watch(front)
            if let front, front.isReadyForCommentMention {
                window = front
                break
            }
            await environment.poll()
            if Task.isCancelled { return }
            guard sameAccount(tap) else { return signpost.end("cancelled") }
        }
        guard let window else { return }
        baseline.settle(window)
        // The chat changed while the route waited: the card is looked up again.
        var lookups = 0
        while environment.changes(tap) != checkedAt {
            lookups += 1
            guard lookups <= FixedChoices.commentMentionRelookups else { return await fallBack() }
            checkedAt = environment.changes(tap)
            let again = await environment.target(tap)
            guard !Task.isCancelled else { return }
            guard sameAccount(tap) else { return signpost.end("cancelled") }
            guard let again, again.host == tap.host, again.comment == tap.comment else { return await fallBack() }
            target = again
        }
        // Only a card that does not pass takes the chat path.
        guard !baseline.started(in: window), sameAccount(tap) else { return signpost.end("cancelled") }
        guard environment.stillValid(tap) else { return await fallBack() }
        // Until the opening turn the route is still this one's: a cancel meanwhile makes the turn do nothing.
        self.signpost = nil
        handed = (generation, signpost)
        let changedAt = checkedAt
        let chat = ChatPath(tap: tap, sceneID: sceneID, baseline: baseline, signpost: signpost, generation: generation, bound: true)
        let ticket = baseline.ticket(for: window)
        window.openCommentMention(
            target,
            check: { [weak self, weak window, environment] in
                guard let self, self.handed?.generation == generation else { return false }
                // Cancelled, so `otherwise` does nothing. The window's state is left out here: the route's own dismissal may
                // change it.
                guard let window, baseline.actionsMatch(in: window), Self.accountMatches(environment, tap) else {
                    self.handed?.signpost.end("cancelled")
                    self.handed = nil
                    return false
                }
                guard environment.stillValid(tap), environment.changes(tap) == changedAt else { return false }
                self.handed = nil
                return true
            },
            otherwise: { [weak self] in
                guard let self, self.handed?.generation == generation else { return }
                self.handed = nil
                self.startChatPath(chat)
            },
            signpost: signpost,
            cause: .late(ticket, door: "commentMention")
        )
    }

    // MARK: The chat path

    /// The chat path from the window's opening turn: in that turn when the chat can open now, else as the route's own task.
    private func startChatPath(_ chat: ChatPath) {
        signpost = chat.signpost
        guard waitsForChat(chat) else { return openChat(chat) }
        startTask { await $0.takeChatPath(chat) }
    }

    /// The chat path: waits, up to `chatWait`, for the window and for the chat to arrive, then opens what it can. Each check runs
    /// at the moment it acts.
    private func takeChatPath(_ chat: ChatPath) async {
        let deadline = ContinuousClock.now + environment.chatWait
        while true {
            guard chatStands(chat, in: environment.window(chat.sceneID)) else {
                signpost = nil
                return chat.signpost.end("cancelled")
            }
            guard waitsForChat(chat), ContinuousClock.now < deadline else { break }
            await environment.poll()
            if Task.isCancelled { return }
        }
        openChat(chat)
    }

    private func waitsForChat(_ chat: ChatPath) -> Bool {
        guard let window = environment.window(chat.sceneID), window.isReadyForCommentMention else { return true }
        return sameAccount(chat.tap) && environment.chatPlace(chat.tap) == .missing
    }

    private func chatStands(_ chat: ChatPath, in window: (any CommentMentionWindow)?) -> Bool {
        !chat.baseline.started(in: window) && (!chat.bound || sameAccount(chat.tap))
    }

    /// Checked now and again in the turn that opens it: there the person's count only, as the route's own closing changes the
    /// window's state.
    private func openChat(_ chat: ChatPath) {
        self.signpost = nil
        let signpost = chat.signpost
        guard let window = environment.window(chat.sceneID) else { return signpost.end("chat") }
        guard chatStands(chat, in: window) else { return signpost.end("cancelled") }
        let tap = chat.tap, generation = chat.generation, baseline = chat.baseline, bound = chat.bound
        let listed = sameAccount(tap) && environment.chatPlace(tap) == .chats
        handed = (generation, signpost)
        let ticket = baseline.ticket(for: window)
        window.openCommentMentionChat(
            conversationID: listed ? tap.conversationID : nil,
            check: { [weak self, weak window, environment] in
                guard let self, self.handed?.generation == generation else { return false }
                self.handed = nil
                guard let window, baseline.actionsMatch(in: window), !bound || Self.accountMatches(environment, tap) else {
                    signpost.end("cancelled")
                    return false
                }
                signpost.end("chat")
                return true
            },
            cause: .late(ticket, door: "commentMention.chat")
        )
    }

    private func sameAccount(_ tap: CommentMentionTap) -> Bool { Self.accountMatches(environment, tap) }

    private static func accountMatches(_ environment: Environment, _ tap: CommentMentionTap) -> Bool {
        if case .ready(let id) = environment.account() { return same(id, tap.accountID) }
        return false
    }

    static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    /// `work`'s answer, or false once `limit` has passed (the work goes on, unheard). A route cancelled first starts no work, and
    /// neither does a race already over when the work's task gets its first turn.
    ///
    /// `start` runs each of the two as a task (a test holds them back to order their turns).
    /// `start` runs each of the two as a task (a test holds them back to order their turns).
    static func within(
        _ limit: Duration, wait: @escaping @MainActor (Duration) async -> Void,
        start: @MainActor (@escaping @MainActor () async -> Void) -> Task<Void, Never> = { job in Task { @MainActor in await job() } },
        _ work: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let race = Race()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                race.start(continuation)
                // `add` runs in this turn, before the task's first: an answer by then cancels it.
                race.add(start {
                    guard !Task.isCancelled else { return }
                    race.finish(await work())
                })
                race.add(start {
                    await wait(limit)
                    race.finish(false)
                })
            }
        } onCancel: {
            Task { @MainActor in race.finish(false) }
        }
    }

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

    /// One open browser window as `pickWindow` sees it, so tests need no real `UIWindowScene`s.
    public nonisolated struct WindowCandidate<Window> {
        public let window: Window
        /// `UISceneSession.persistentIdentifier`, if attached.
        public let sceneID: String?
        public let isConnected: Bool
        public let isKeyWindow: Bool
        public let isForegroundActive: Bool

        public init(
            window: Window, sceneID: String?, isConnected: Bool = true, isKeyWindow: Bool, isForegroundActive: Bool
        ) {
            self.window = window
            self.sceneID = sceneID
            self.isConnected = isConnected
            self.isKeyWindow = isKeyWindow
            self.isForegroundActive = isForegroundActive
        }
    }

    /// Picks which open window a comment-mention tap lands in:
    /// 1) the window whose scene matches `sceneID`; when that scene is connected but has no browser yet, nil, so the route waits
    ///    for it;
    /// 2) else the window of the most recently activated scene (`recentSceneIDs`, newest first);
    /// 3) else the existing order (key window, first foreground-active window, first window).
    /// A retained browser from a closed scene never wins.
    public nonisolated static func pickWindow<W>(
        candidates: [WindowCandidate<W>], connectedSceneIDs: Set<String>, sceneID: String?, recentSceneIDs: [String]
    ) -> W? {
        let live = candidates.filter { candidate in
            guard candidate.isConnected, let id = candidate.sceneID else { return false }
            return connectedSceneIDs.contains(id)
        }
        if let sceneID {
            if let matched = live.first(where: { $0.sceneID == sceneID }) {
                return matched.window
            }
            // Wait for the tapped scene's browser rather than open in another ready window.
            if connectedSceneIDs.contains(sceneID) {
                return nil
            }
        }
        for recent in recentSceneIDs {
            if let matched = live.first(where: { $0.sceneID == recent }) {
                return matched.window
            }
        }
        return live.first(where: \.isKeyWindow)?.window
            ?? live.first(where: \.isForegroundActive)?.window
            ?? live.first?.window
    }
}

extension CommentMentionRoute.Environment {
    public static func live(
        service: MessagesService,
        window: @escaping @MainActor (String?) -> (any CommentMentionWindow)?,
        windows: @escaping @MainActor () -> [any CommentMentionWindow] = { [] }
    ) -> Self {
        Self(
            account: { Self.account(of: service.account) },
            catchUp: { await service.catchUpForCommentMention() },
            target: { await service.commentMentionTarget(for: $0) },
            stillValid: { Self.stillValid($0, in: service) },
            window: window, windows: windows, chatPlace: { Self.chatPlace($0, in: service) },
            changes: { service.messageChangeCount(for: $0.conversationID) }
        )
    }

    static func chatPlace(_ tap: CommentMentionTap, in service: MessagesService) -> ChatPlace {
        let id = tap.conversationID.lowercased()
        if service.conversations.contains(where: { $0.id.lowercased() == id }) { return .chats }
        if service.requests.contains(where: { $0.id.lowercased() == id }) { return .requests }
        return .missing
    }

    static func account(of state: MessagesAccountState) -> Account {
        switch state {
        case .loading, .settingUp: .loading
        case .ready(let account): .ready(account.id)
        case .signedOut, .needsHandle, .signInAgain, .updateRequired, .banned: .elsewhere
        }
    }

    /// The conversation when it is, right now, an accepted DM whose peer is not blocked. Nil for anything else.
    static func unblockedAcceptedDM(conversationID: String, in service: MessagesService) -> ConversationSummary? {
        let id = conversationID.lowercased()
        guard let chat = service.conversations.first(where: { $0.id.lowercased() == id }), chat.kind == .dm, !chat.isWaitingForAccept,
              let peer = chat.peer, !peer.isBlocked, !service.blockedAccountIDs.contains(where: { CommentMentionRoute.same($0, peer.id) })
        else { return nil }
        return chat
    }

    /// The check again from what the service has published, or what was just set here.
    static func stillValid(_ tap: CommentMentionTap, in service: MessagesService) -> Bool {
        guard case .ready(let account) = service.account, CommentMentionRoute.same(account.id, tap.accountID) else { return false }
        let id = tap.conversationID.lowercased()
        guard let chat = unblockedAcceptedDM(conversationID: id, in: service),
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
    /// `-PlainTestCommentMentionTap <host>/<comment id> <page>`: a mention row's tap made up for the UI tests. With
    /// `-PlainTestCommentMentionTapLater` the tap comes when the test posts the Darwin notification `testTapNotification`;
    /// without it, at launch, before any window.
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

    /// Every check passes; the made-up chat is never stored, so the chat path waits for nothing and opens Messages.
    public static func testEnvironment(
        target: CommentMentionTarget,
        window: @escaping @MainActor (String?) -> (any CommentMentionWindow)?,
        windows: @escaping @MainActor () -> [any CommentMentionWindow] = { [] }
    ) -> Environment {
        Environment(
            account: { .ready("00000000-0000-7000-8000-000000000001") }, catchUp: { true }, target: { _ in target },
            stillValid: { _ in true }, window: window, windows: windows, chatPlace: { _ in .missing }, chatWait: .zero
        )
    }
}
#endif
#endif
