import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Owner 2026-12-07, TestFlight 2612071607: after Plain was installed again and signed in, a
/// message to a friend he had talked with before showed "Not sent" and Retry did nothing; no send
/// reached the server. A new phone of the account (the old one signed out and dropped from the
/// list) must send into every conversation it finds.
@Suite(.serialized) struct NewPhoneSendTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func phone(cloud: InMemorySecretStore, secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
    }

    private func connect(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 20) { await d.probe.connection == .connected }
    }

    /// Ana and Ben talk; Ana signs out on her only phone and sets Plain up again on a new one with
    /// her key (iCloud Keychain). `anaStarts`: Ana made the DM, so its commit is signed by the
    /// phone that is gone.
    private func talkThenReinstall(
        anaStarts: Bool, directory: URL? = nil
    ) async throws -> (ana: TestDevice, ben: TestDevice, conversation: String, cloud: InMemorySecretStore) {
        let cloud = InMemorySecretStore()
        let old = await phone(cloud: cloud)
        try await old.signUp(name: "ana", handle: "ana")
        let ben = await phone(cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        try await connect(old)
        try await connect(ben)
        let conversation: String
        if anaStarts {
            conversation = try await old.engine.openConversation(withAccount: try await old.engine.lookUp(handle: "ben").id)
            _ = await old.send("hi", in: conversation)
            try await eventually("Ben has it") { await ben.texts(in: conversation) == ["hi"] }
            _ = await ben.send("hey", in: conversation)
        } else {
            conversation = try await ben.engine.openConversation(withAccount: try await ben.engine.lookUp(handle: "ana").id)
            _ = await ben.send("hey", in: conversation)
            try await eventually("Ana has it") { await old.texts(in: conversation) == ["hey"] }
            _ = await old.send("hi", in: conversation)
        }
        try await eventually("both lines", seconds: 15) {
            let b = await ben.texts(in: conversation).count, a = await old.texts(in: conversation).count
            return a == 2 && b == 2
        }
        // Give the history log its upload.
        try await Task.sleep(for: .milliseconds(300))
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        await old.engine.setActive(false)
        await old.probe.stop()

        let ana = await phone(cloud: cloud, directory: directory)
        try await ana.engine.signInForDevelopment(name: "ana")
        try await eventually("the new phone is ready", seconds: 20) { await ana.probe.account.isReady }
        try await connect(ana)
        try await eventually("the conversation is back", seconds: 20) { await ana.probe.conversations.contains { $0.id == conversation } }
        return (ana, ben, conversation, cloud)
    }

    @Test(arguments: [true, false]) func aNewPhoneSendsIntoAnOldConversation(anaStarts: Bool) async throws {
        let (ana, ben, conversation, _) = try await talkThenReinstall(anaStarts: anaStarts)
        let before = await ben.texts(in: conversation).count
        _ = await ana.send("from the new phone", in: conversation)
        try await eventually("Ben has it", seconds: 20) { await ben.texts(in: conversation).last == "from the new phone" }
        #expect(await ben.texts(in: conversation).count == before + 1)
        #expect(await [.sent, .delivered, .read].contains(ana.item("from the new phone", in: conversation)?.delivery))
        for d in [ana, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// The same after Plain starts again on the new phone: the conversation's chain is rebuilt
    /// from what the phone stored, and the old phone's commit still checks.
    @Test(arguments: [true, false]) func aNewPhoneSendsAfterARelaunch(anaStarts: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-newphone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (first, ben, conversation, cloud) = try await talkThenReinstall(anaStarts: anaStarts, directory: directory)
        await first.engine.setActive(false)
        await first.probe.stop()
        let ana = await phone(cloud: cloud, secrets: first.secrets, directory: directory)
        try await eventually("Ana is back") { await ana.probe.account.isReady }
        try await connect(ana)
        _ = await ana.send("after a relaunch", in: conversation)
        try await eventually("Ben has it", seconds: 20) { await ben.texts(in: conversation).last == "after a relaunch" }
        #expect(await [.sent, .delivered, .read].contains(ana.item("after a relaunch", in: conversation)?.delivery))
        for d in [ana, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// A phone already in that state when it updates (its pin kept none of the old phone's lists,
    /// and a message failed there): the next send rebuilds the chain, the failed message goes at
    /// the next connect by itself, and Retry works.
    @Test func aStuckPhoneRecoversOnUpdate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-newphone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (first, ben, conversation, cloud) = try await talkThenReinstall(anaStarts: true, directory: directory)
        // What the earlier build kept: the pin without the earlier lists.
        let own = try #require(await first.engine.own?.account)
        _ = try await first.engine.store?.write { db in
            try db.execute(sql: "UPDATE contact SET trust_record = NULL WHERE account_id = ?", arguments: [own.uuidString])
        }
        await first.engine.setActive(false)
        await first.probe.stop()

        // The lists don't answer at first: the send fails, as it did, with no POST.
        await server.fail("devices/history", times: 1000)
        let ana = await phone(cloud: cloud, secrets: first.secrets, directory: directory)
        try await eventually("Ana is back") { await ana.probe.account.isReady }
        try await connect(ana)
        let stuck = await ana.send("stuck", in: conversation)
        let retried = await ana.send("retried", in: conversation)
        try await eventually("failed") { await ana.item("retried", in: conversation)?.delivery == .failed }
        #expect(await ana.item("stuck", in: conversation)?.delivery == .failed)

        await server.fail("devices/history", times: 0)
        await ana.engine.retry(messageID: retried, conversationID: conversation)
        try await eventually("Retry sends it", seconds: 20) { await ben.texts(in: conversation).contains("retried") }
        await server.dropStreams()
        try await eventually("the stuck one goes at the connect", seconds: 20) { await ben.texts(in: conversation).contains("stuck") }
        _ = stuck
        for d in [ana, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}
