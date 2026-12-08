import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A link card shared on one phone shows its picture on the account's other phones too. Before,
/// a copy of one's own card from the queue recorded no picture row, so the second phone showed
/// the card without its picture for good.
@Suite(.serialized) struct OwnCardPictureTests {
    let server = FakeServer()
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-own-card-\(UUID().uuidString)")

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore()) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: root.appending(path: UUID().uuidString))
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
    }

    /// Another phone of the account (its key came through iCloud Keychain), online.
    private func phone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    private func card(_ d: TestDevice, _ conversation: String) async -> MessageCard? {
        let item = await d.engine.messages(conversationID: conversation, limit: 50).items.last
        if case .card(let card, _)? = item?.content { return card }
        return nil
    }

    @Test func anOwnCardFromAnotherPhoneFetchesItsPicture() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let ana = await device()
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let ben = await device()
        try await ben.signUp(name: "ben", handle: "ben")
        try await online(ben)
        let conversation = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben has hi", seconds: 30) { await ben.texts(in: conversation) == ["hi"] }
        let ana2 = try await phone(of: ana, name: "ana")
        try await eventually("ana2 has the chat", seconds: 30) { await ana2.probe.conversations.contains { $0.id == conversation } }

        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let link = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        #expect(await ana.engine.send(OutgoingMessage(text: "this one", card: link, cardImage: jpeg), id: id, sentAt: Date(), conversationID: conversation))
        let line = "card:https://example.com/trail:this one"
        try await eventually("ana2 has her card", seconds: 30) { await ana2.texts(in: conversation).last == line }
        try await eventually("ana2 shows its picture", seconds: 30) { await card(ana2, conversation)?.imageFile != nil }
        try await eventually("Ben shows it too", seconds: 30) { await card(ben, conversation)?.imageFile != nil }
        // The sending phone keeps the picture it sent.
        #expect(await card(ana, conversation)?.imageFile != nil)
        // One fetch each for Ana's second phone and Ben, none for the phone that sent it.
        #expect(await server.downloads.values.reduce(0, +) == 2)
        for d in [ana, ana2, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}
