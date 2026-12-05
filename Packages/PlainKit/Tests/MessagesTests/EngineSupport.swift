import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Collects what an engine publishes, so a test can wait for a state.
actor Probe {
    private(set) var account = MessagesAccountState.loading
    private(set) var connection = MessagesConnection.offline
    private(set) var conversations: [ConversationSummary] = []
    private(set) var requests: [FriendRequest] = []
    private(set) var friends: [Friend] = []
    private(set) var blocked: Set<String> = []
    private(set) var unsent = 0
    private(set) var changes = 0
    private var task: Task<Void, Never>?

    func attach(_ engine: MessagesEngine) {
        let events = engine.events()
        task = Task { [weak self] in
            for await event in events { await self?.apply(event) }
        }
    }

    func stop() { task?.cancel() }

    private func apply(_ event: MessagesBackendEvent) {
        switch event {
        case .account(let v): account = v
        case .connection(let v): connection = v
        case .conversations(let v): conversations = v
        case .requests(let v): requests = v
        case .friends(let v): friends = v
        case .blocked(let v): blocked = v
        case .unsentCount(let v): unsent = v
        case .messagesChanged: changes += 1
        default: break
        }
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

/// Polls until `condition` holds; throws after `seconds`.
func eventually(_ what: String, seconds: Double = 10, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TimedOut(what: what)
}

/// One person on one device: an engine with its own Keychain, store and probe.
struct TestDevice {
    let engine: MessagesEngine
    let probe: Probe
    let secrets: InMemorySecretStore

    static func make(
        transport: any MessagesTransport, baseURL: URL, secret: String?, secrets: InMemorySecretStore = InMemorySecretStore(),
        directory: URL? = nil, sleep: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async -> TestDevice {
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: secrets, transport: transport, devAuthSecret: secret
        )
        config.baseURL = baseURL
        if let sleep { config.sleep = sleep }
        let engine = MessagesEngine(config)
        let probe = Probe()
        await probe.attach(engine)
        return TestDevice(engine: engine, probe: probe, secrets: secrets)
    }

    /// Signs in, takes a handle and waits until the device is enrolled.
    func signUp(name: String, handle: String) async throws {
        try await engine.signInForDevelopment(name: name)
        try await eventually("the handle step") { if case .needsHandle = await probe.account { true } else { false } }
        try await engine.setHandle(handle)
        try await eventually("enrollment") { await probe.account.isReady }
    }

    var accountID: String {
        get async { await probe.account.account?.id ?? "" }
    }

    func texts(in conversation: String) async -> [String] {
        await engine.messages(conversationID: conversation, limit: 200).items.map { item in
            switch item.content {
            case .text(let t): t
            case .card(let c, let t): "card:\(c.url.absoluteString):\(t ?? "")"
            case .unsent: "<unsent>"
            case .unreadable: "<unreadable>"
            case .unsupported: "<unsupported>"
            }
        }
    }

    func item(_ text: String, in conversation: String) async -> MessageItem? {
        await engine.messages(conversationID: conversation, limit: 200).items.first { $0.text == text }
    }

    func send(_ text: String, in conversation: String, replyTo: String? = nil) async -> String {
        let id = Identifiers.makeClientID(nowMs: UInt64(Date().timeIntervalSince1970 * 1000)).uuidString
        await engine.send(OutgoingMessage(text: text, replyTo: replyTo), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }
}
