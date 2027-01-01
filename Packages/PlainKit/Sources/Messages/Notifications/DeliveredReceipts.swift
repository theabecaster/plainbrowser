import Foundation
import MessagesCore
import Synchronization

/// A message whose notification was made, for the receipt that tells its sender it arrived.
public struct ShownMessage: Equatable, Sendable {
    let id: ID16
    let sender: ID16
    let conversation: ID16
    /// The session it was opened under: the receipt goes under no other.
    let session: MessagesSessionFile

    /// Nil for what tells its sender nothing: a reaction, a countdown's change, an unsend, a clear,
    /// a request, and a push that could not be opened.
    init?(_ decision: NotificationDecision, session: MessagesSessionFile?) {
        guard case .show(let plan) = decision, plan.isMessage, let session,
              let id = plan.messageID, let sender = plan.sender, let conversation = plan.conversation
        else { return nil }
        self.init(id: id, sender: sender.accountID, conversation: conversation, session: session)
    }

    init(id: ID16, sender: ID16, conversation: ID16, session: MessagesSessionFile) {
        self.id = id
        self.sender = sender
        self.conversation = conversation
        self.session = session
    }

    func goes(with other: ShownMessage) -> Bool {
        sender == other.sender && conversation == other.conversation && session == other.session
    }
}

/// Where `NotificationPresenter.process` leaves the message it made a notification of.
public final class ShownMessageSlot: Sendable {
    private let held = Mutex<ShownMessage?>(nil)
    public init() {}
    public var message: ShownMessage? { held.withLock { $0 } }
    func set(_ message: ShownMessage?) { held.withLock { $0 = message } }
}

/// The notification extension's `delivered` receipts (protocol §14). The caller hands the
/// notification to iOS first. One try each, one at a time, nothing kept: what does not go here goes
/// when Plain runs.
public actor DeliveredReceipts {
    typealias Post = @Sendable (_ messages: [ID16], _ shown: ShownMessage) async -> Void

    private static let transport = URLSessionTransport(longestAnswer: NotificationChoices.receiptMaxAnswerBytes)
    /// One for the process: iOS hands a burst to several `NotificationService` objects in it.
    public static let shared = DeliveredReceipts { messages, shown in
        guard let environment = MessagesSharedEnvironment.current() else { return }
        let sender = ShareSender(
            files: environment.files, secrets: KeychainSecretStore.make(configuration: environment.keychain, process: .appExtension),
            api: MessagesAPI(
                baseURL: environment.api, clientHeader: QueueRowFetch.clientHeader(), transport: transport,
                timeout: NotificationChoices.receiptSilence
            )
        )
        await sender.sendDelivered(messages, for: shown)
    }

    private let limit: Duration
    private let perMinute: Int
    private let port: any SharedLockAssertionPort
    private let now: @Sendable () -> ContinuousClock.Instant
    private let post: Post

    private var waiting: [ShownMessage] = []
    private var current: Run?
    private var starts: [ContinuousClock.Instant] = []

    /// The work under one stretch of background time. iOS ends it from a thread of its own, perhaps
    /// before the work is here, and suspends the process as soon as its handler returns: the work
    /// can then unwind much later, beside the next stretch.
    private final class Run: Sendable {
        private let state = Mutex<(work: Task<Void, Never>?, isOver: Bool)>((nil, false))
        var isOver: Bool { state.withLock { $0.isOver } }

        func start(_ body: @escaping @Sendable () async -> Void) {
            state.withLock {
                guard !$0.isOver else { return }
                $0.work = Task { await body() }
            }
        }

        func end() {
            state.withLock {
                $0.isOver = true
                $0.work?.cancel()
            }
        }
    }

    init(
        limit: Duration = NotificationChoices.receiptLimit, perMinute: Int = NotificationChoices.receiptsPerMinute,
        port: any SharedLockAssertionPort = ProcessInfoAssertionPort.shared,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, post: @escaping Post
    ) {
        self.limit = limit
        self.perMinute = perMinute
        self.port = port
        self.now = now
        self.post = post
    }

    /// Returns at once. What comes while another receipt is on its way waits for it, and the
    /// messages of one sender in one chat then share a receipt.
    public func send(_ shown: ShownMessage) {
        guard hasRoom() else { return }
        if let current, !current.isOver { return waiting.append(shown) }
        // What an ended stretch left waiting is the app's to tell.
        waiting = [shown]
        let run = Run()
        current = run
        port.start(
            name: "Message received",
            onExpire: { run.end() },
            completion: { background in
                guard let background else { return run.end() }
                run.start {
                    await self.sendAll(in: run)
                    background.end()
                }
            }
        )
    }

    private func sendAll(in run: Run) async {
        while current === run, !run.isOver, let (messages, shown) = next() {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [post] in await post(messages, shown) }
                group.addTask { [limit] in try? await Task.sleep(for: limit) }
                await group.next()
                group.cancelAll()
            }
        }
        guard current === run else { return }
        waiting = []
        current = nil
    }

    private func next() -> ([ID16], ShownMessage)? {
        guard let first = waiting.first, hasRoom() else { return nil }
        starts.append(now())
        let together = waiting.filter(first.goes)
        waiting.removeAll(where: first.goes)
        return (together.map(\.id), first)
    }

    private func hasRoom() -> Bool {
        let moment = now()
        starts.removeAll { moment - $0 >= .seconds(60) }
        return starts.count < perMinute
    }
}
