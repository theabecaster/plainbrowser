import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// What a phone that just signed in says of the history still to come
/// (docs/messages-account-data.md §4.4).
@Suite(.serialized) struct FirstHistoryTests {
    private static let log = "GET /v1/history/records", queue = "GET /v1/queue"
    private let server = FakeServer()

    private func device(_ secrets: InMemorySecretStore, directory: URL? = nil) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory,
            sleep: MentionsEngineTests.fastSleep
        )
    }

    private func signUp(_ name: String) async throws -> TestDevice {
        let d = await device(InMemorySecretStore())
        try await d.signUp(name: name, handle: name)
        await d.engine.setActive(true)
        try await eventually("\(name) connected") { await d.probe.connection == .connected }
        return d
    }

    /// Ana's account with one chat in its log, and no phone of hers running.
    private func anaWithAChat() async throws -> (secrets: InMemorySecretStore, chat: String, ben: TestDevice) {
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hello", in: chat)
        try await eventually("the log has it") { await server.historyCount("ana") >= 1 }
        let secrets = try await keyOnly(of: ana)
        try await stop(ana)
        return (secrets, chat, ben)
    }

    private func keyOnly(of d: TestDevice) async throws -> InMemorySecretStore {
        let secrets = InMemorySecretStore(), account = try #require(ID16(uuidString: await d.accountID))
        try secrets.store(try #require(try d.secrets.accountKey(account)), account: account)
        return secrets
    }

    private func stop(_ d: TestDevice) async throws {
        await d.engine.setActive(false)
        try await d.engine.closeForTest()
        await d.probe.stop()
    }

    private func isOwed(_ d: TestDevice) async throws -> Bool {
        let store = try #require(await d.engine.store)
        return try await store.read { db in try FirstHistoryRead.isOwed(in: db) }
    }

    private func folder() -> URL { FileManager.default.temporaryDirectory.appending(path: "first-history-\(UUID())") }

    @Test func aNewPhoneSaysItsHistoryIsComingUntilItIsHere() async throws {
        let (secrets, chat, ben) = try await anaWithAChat()
        await server.hold(Self.queue, of: "ana")
        await server.hold(Self.log, of: "ana")
        let ana = await device(secrets)
        try await ana.engine.signInForDevelopment(name: "ana")
        await ana.engine.setActive(true)
        try await eventually("ready") { await ana.probe.account.isReady }
        try await eventually("no chat yet, and it says so") { await ana.probe.history == .coming }
        #expect(await ana.probe.conversations.isEmpty)

        await server.release(Self.queue)
        try await eventually("the chat, before its messages") { await ana.probe.conversations.contains { $0.id == chat } }
        try await eventually("the log is asked") { await server.waitingCount(Self.log) >= 1 }
        #expect(await ana.texts(in: chat).isEmpty)
        #expect(await ana.probe.history == .coming)

        await server.release(Self.log)
        try await eventually("read to its end") { await ana.probe.history == .here }
        #expect(await ana.texts(in: chat) == ["hello"])
        #expect(await ana.probe.histories == [.coming, .here])
        #expect(await !ana.probe.saidEmpty)
        #expect(try await !isOwed(ana))
        try await stop(ana)
        try await stop(ben)
    }

    @Test func anAccountWithNothingEndsTheWait() async throws {
        let first = try await signUp("ana")
        let secrets = try await keyOnly(of: first)
        try await stop(first)
        let ana = await device(secrets)
        try await ana.engine.signInForDevelopment(name: "ana")
        await ana.engine.setActive(true)
        try await eventually("read to its end") { await ana.probe.histories == [.coming, .here] }
        #expect(await ana.probe.conversations.isEmpty)
        try await stop(ana)
    }

    /// The queue brings the chats: a log read to its end before it says nothing about them.
    @Test func theLogsEndBeforeTheQueuesEndsNothing() async throws {
        let (secrets, chat, ben) = try await anaWithAChat()
        await server.hold(Self.queue, of: "ana")
        let ana = await device(secrets)
        try await ana.engine.signInForDevelopment(name: "ana")
        await ana.engine.setActive(true)
        try await eventually("the queue is asked") { await server.waitingCount(Self.queue) >= 1 }
        #expect(await ana.engine.readHistory())
        #expect(try await isOwed(ana))
        try await eventually("still coming") { await ana.probe.history == .coming }
        await server.release(Self.queue)
        try await eventually("read to its end") { await ana.probe.history == .here }
        #expect(await ana.probe.conversations.contains { $0.id == chat })
        #expect(await ana.probe.histories == [.coming, .here])
        try await stop(ana)
        try await stop(ben)
    }

    @Test func aFailedReadIsNoWait() async throws {
        let (secrets, chat, ben) = try await anaWithAChat()
        await server.fail("/v1/history/records", times: 10_000, of: "ana")
        let ana = await device(secrets)
        try await ana.engine.signInForDevelopment(name: "ana")
        await ana.engine.setActive(true)
        try await eventually("connected") { await ana.probe.connection == .connected }
        try await eventually("stopped") { await ana.probe.history == .stopped }
        #expect(try await isOwed(ana))
        await server.fail("/v1/history/records", times: 0, of: "ana")
        #expect(await ana.engine.readHistory())
        try await eventually("read to its end") { await ana.probe.history == .here }
        #expect(await ana.texts(in: chat) == ["hello"])
        try await stop(ana)
        try await stop(ben)
    }

    /// The Keychain gives no account key for a while: nothing was read, so the list is not empty yet.
    @Test func aKeyThatCannotBeReadEndsNothing() async throws {
        let (secrets, chat, ben) = try await anaWithAChat()
        let home = folder()
        defer { try? FileManager.default.removeItem(at: home) }
        await server.fail("/v1/history/records", times: 10_000, of: "ana")
        let first = await device(secrets, directory: home)
        try await first.engine.signInForDevelopment(name: "ana")
        await first.engine.setActive(true)
        try await eventually("stopped") { await first.probe.history == .stopped }
        try await stop(first)
        await first.engine.closeStore()

        await server.fail("/v1/history/records", times: 0, of: "ana")
        secrets.refusesRead = { item in
            switch item {
            case .accountKey, .localAccountKey, .syncedAccountKey, .keptAccountKey: true
            default: false
            }
        }
        let again = await device(secrets, directory: home)
        await again.engine.setActive(true)
        try await eventually("connected") { await again.probe.connection == .connected }
        try await eventually("stopped, not empty") { await again.probe.history == .stopped }
        #expect(await !again.probe.histories.contains(.here))
        #expect(try await isOwed(again))
        secrets.refusesRead = nil
        #expect(await again.engine.readHistory())
        try await eventually("read to its end") { await again.probe.history == .here }
        #expect(await again.texts(in: chat) == ["hello"])
        try await stop(again)
        try await stop(ben)
    }

    /// A second pass asked for while the first reads may fail: the history is here all the same.
    @Test func aLaterPassThatFailsTakesNothingBack() async throws {
        let (secrets, chat, ben) = try await anaWithAChat()
        await server.hold(Self.queue, of: "ana")
        let ana = await device(secrets), engine = ana.engine
        try await engine.signInForDevelopment(name: "ana")
        await engine.setActive(true)
        try await eventually("the queue is asked") { await server.waitingCount(Self.queue) >= 1 }
        #expect(await engine.readHistory())
        // The pass after the queue's end reads the log; the one asked for meanwhile gets no answer.
        await server.holdAnswers("/v1/history/records", of: "ana", true)
        await server.release(Self.queue)
        try await eventually("the queue has ended") { await engine.hasFirstQueue }
        try await eventually("the log answered, held") { await server.answersWaiting("/v1/history/records") >= 1 }
        await server.fail("/v1/history/records", times: 10_000, of: "ana")
        let second = Task { await engine.readHistory() }
        try await eventually("a second pass waits") { await engine.asksHistoryAgain }
        await server.releaseAnswers("/v1/history/records")
        #expect(await !second.value)
        try await eventually("read to its end") { await ana.probe.history == .here }
        #expect(await ana.texts(in: chat) == ["hello"])
        #expect(await ana.probe.histories == [.coming, .here])
        try await stop(ana)
        try await stop(ben)
    }

    /// Uploads share the stop: no timer of the read's own ends the wait then.
    @Test func historyThatStoppedIsNoWait() {
        var retry = HistoryRetry()
        retry.first = FirstHistoryRead(isOwed: true)
        #expect(retry.firstState == .coming)
        _ = retry.failed(StoreRetired(), fileGone: false, pass: .flush)
        #expect(retry.firstState == .stopped)
    }

    /// Nor does one that has no chat at all.
    @Test func aPhoneThatReadItsHistoryNeverWaitsAgain() async throws {
        let secrets = InMemorySecretStore(), home = folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = await device(secrets, directory: home)
        try await first.signUp(name: "ana", handle: "ana")
        await first.engine.setActive(true)
        try await eventually("read to its end") { await first.probe.histories.last == .here }
        try await stop(first)
        await first.engine.closeStore()

        await server.hold(Self.queue, of: "ana")
        await server.hold(Self.log, of: "ana")
        let again = await device(secrets, directory: home)
        await again.engine.setActive(true)
        try await eventually("the queue is asked") { await server.waitingCount(Self.queue) >= 1 }
        await server.release(Self.queue)
        try await eventually("the log is asked") { await server.waitingCount(Self.log) >= 1 }
        await server.release(Self.log)
        try await eventually("connected") { await again.probe.connection == .connected }
        #expect(await again.probe.histories.isEmpty)
        try await stop(again)
    }

    @Test func aPhoneClosedInTheMiddleStillWaitsWhenItOpens() async throws {
        let (secrets, chat, ben) = try await anaWithAChat()
        let home = folder()
        defer { try? FileManager.default.removeItem(at: home) }
        await server.fail("/v1/history/records", times: 10_000, of: "ana")
        let first = await device(secrets, directory: home)
        try await first.engine.signInForDevelopment(name: "ana")
        await first.engine.setActive(true)
        try await eventually("stopped") { await first.probe.history == .stopped }
        try await stop(first)
        await first.engine.closeStore()

        await server.fail("/v1/history/records", times: 0, of: "ana")
        await server.hold(Self.log, of: "ana")
        let again = await device(secrets, directory: home)
        await again.engine.setActive(true)
        try await eventually("the chat is there, its messages to come") {
            let listed = await again.probe.conversations.contains { $0.id == chat }
            let history = await again.probe.history
            return listed && history == .coming
        }
        await server.release(Self.log)
        try await eventually("read to its end") { await again.probe.history == .here }
        #expect(await again.texts(in: chat) == ["hello"])
        try await stop(again)
        try await stop(ben)
    }
}

extension MessagesEngine {
    fileprivate var hasFirstQueue: Bool { scope?.historyRetry.first.hasQueue ?? false }
    fileprivate var asksHistoryAgain: Bool { scope?.historyReadAgain ?? false }
}
