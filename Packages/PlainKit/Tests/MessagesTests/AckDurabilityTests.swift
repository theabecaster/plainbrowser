import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The queue is acknowledged after a batch commits, without waiting for attachment bytes (storage
/// S6.4, S6.8). That is safe only because the commit holds the attachment's row with its ref (id,
/// key, hash): the next run fetches it from there, although the server no longer has the queue row.
@Suite(.serialized) struct AckDurabilityTests {
    private struct Phones {
        let server: FakeServer
        let ana: TestDevice
        let ben: TestDevice
        let benSecrets: InMemorySecretStore
        let directory: URL
        let conversation: String
    }

    /// Ben's phone keeps its folder and Keychain so it can be launched again.
    private func phones() async throws -> Phones {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-ack-\(UUID().uuidString)")
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let secrets = InMemorySecretStore()
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let conversation = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben has hi") { await ben.texts(in: conversation) == ["hi"] }
        return Phones(server: server, ana: ana, ben: ben, benSecrets: secrets, directory: directory, conversation: conversation)
    }

    private func relaunch(_ p: Phones) async throws -> TestDevice {
        try await p.ben.engine.killForTest(p.server)
        await p.ben.probe.stop()
        let back = await TestDevice.make(transport: p.server, baseURL: Pair.base, secret: "x", secrets: p.benSecrets, directory: p.directory)
        try await eventually("Ben is back") { await back.probe.account.isReady }
        await back.engine.setActive(true)
        return back
    }

    private func card(_ d: TestDevice, _ conversation: String) async -> MessageCard? {
        let item = await d.engine.messages(conversationID: conversation, limit: 50).items.last
        if case .card(let card, _)? = item?.content { return card }
        return nil
    }

    @Test func aCardPictureSurvivesAKillAfterTheAck() async throws {
        let p = try await phones()
        defer { try? FileManager.default.removeItem(at: p.directory) }
        let picks = MediaTests.Picks()
        await p.server.hold("/v1/attachments/", of: "ben")
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let link = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await p.ana.engine.nowMs).uuidString
        #expect(await p.ana.engine.send(OutgoingMessage(text: "this one", card: link, cardImage: jpeg), id: id, sentAt: Date(), conversationID: p.conversation))
        try await eventually("Ben has the card", seconds: 20) { await p.ben.texts(in: p.conversation).last == "card:https://example.com/trail:this one" }
        // The server holds no copy any more.
        try await eventually("the fetch waits") { await p.server.waitingCount("/v1/attachments/") == 1 }
        try await eventually("acknowledged") { await p.server.queuedEnvelopes("ben") == 0 }
        #expect(await card(p.ben, p.conversation)?.imageFile == nil)

        let back = try await relaunch(p)
        try await eventually("the new run fetches it", seconds: 20) { await p.server.waitingCount("/v1/attachments/") == 1 }
        await p.server.release("/v1/attachments/")
        try await eventually("the picture is there", seconds: 20) { await card(back, p.conversation)?.imageFile != nil }
        await back.engine.setActive(false)
        await back.probe.stop()
        await p.ana.engine.setActive(false)
        await p.ana.probe.stop()
    }

    @Test func aPhotoSurvivesAKillAfterTheAck() async throws {
        let p = try await phones()
        defer { try? FileManager.default.removeItem(at: p.directory) }
        let picks = MediaTests.Picks()
        await p.server.hold("/v1/attachments/", of: "ben")
        _ = await MediaTests().send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: p.ana, in: p.conversation)
        try await eventually("Ben has the photo's message", seconds: 20) { await p.ben.texts(in: p.conversation).last == "media:1:look" }
        try await eventually("the fetch waits") { await p.server.waitingCount("/v1/attachments/") >= 1 }
        try await eventually("acknowledged") { await p.server.queuedEnvelopes("ben") == 0 }

        let back = try await relaunch(p)
        try await eventually("the new run fetches it", seconds: 20) { await p.server.waitingCount("/v1/attachments/") >= 1 }
        await p.server.release("/v1/attachments/")
        try await eventually("the photo is stored", seconds: 20) {
            let item = await back.engine.messages(conversationID: p.conversation, limit: 50).items.last
            return MediaTests.media(item).first?.state == .ready
        }
        await back.engine.setActive(false)
        await back.probe.stop()
        await p.ana.engine.setActive(false)
        await p.ana.probe.stop()
    }
}

extension MessagesEngine {
    /// The process is gone: nothing of this run reads or writes its folder again. Leaving the front is
    /// not enough, since its downloads go on and would share their files with the next run's.
    fileprivate func killForTest(_ server: FakeServer) async throws {
        let ended = current, base = ended.store?.base
        let loads = ended.loadTasks.values.map(\.task), pictures = ended.pictureDownloads.values.map(\.task)
        #expect(!loads.isEmpty || !pictures.isEmpty, "a download is under way")
        active = false
        ended.retire()
        // Its held requests end unanswered; the next run's are held again.
        while await server.waitingCount("/v1/attachments/") > 0 { await server.releaseNext("/v1/attachments/") }
        try await within("the old run's downloads to end") {
            for task in loads { await task.value }
            for task in pictures { _ = await task.result }
        }
        base?.close()
    }
}
