import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A DM deleted here and started again (New Message: a friend's, or Plain Team's) comes back in
/// the list. Before, the engine answered with the deleted DM's id and kept it deleted: it never
/// listed, and the chat never opened (Plain Team live run, 2026-12-16). Nothing deleted comes
/// back with it, after a relaunch too, and what comes after shows as usual (lead, 2026-12-16).
@Suite(.serialized) struct ReopenDeletedDMTests {
    @Test func aDeletedDMStartedAgainComesBackWithNothingFromBefore() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            clock.advance(seconds)
            // Not a wait for anything: the engine's own wait passes on the test clock, with this
            // short real step so its loops never spin (as `Pair.make`'s).
            try? await Task.sleep(for: .milliseconds(5))
        }
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        try await ben.signUp(name: "ben", handle: "ben")
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-reopen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        try await ana.signUp(name: "ana", handle: "ana")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let benID = await ben.accountID
        let chat = try await ana.engine.openConversation(withAccount: benID)

        // Before the delete: words both ways (one with a link), a photo, a Hide mark, a draft, a
        // pin, a mark unread.
        _ = await ana.send("mine before", in: chat)
        try await eventually("Ben has it") { await ben.said(in: chat).contains("mine before") }
        _ = await ben.send("theirs before https://example.com/before", in: chat)
        try await eventually("Ana has it") { await ana.said(in: chat).contains { $0.hasPrefix("theirs before") } }
        let picks = MediaTests.Picks()
        let photoID = Identifiers.makeClientID(nowMs: await ben.engine.nowMs).uuidString
        #expect(await ben.engine.send(
            OutgoingMessage(text: "a photo before", replyTo: nil, attachments: [OutgoingAttachment(kind: .photo, file: picks.photo(800, 600))]),
            id: photoID, sentAt: Date(), conversationID: chat
        ))
        try await eventually("Ana's photo is here", seconds: 30) {
            let item = await ana.engine.messages(conversationID: chat, limit: 200).items.first { $0.id == photoID }
            return MediaTests.media(item).first?.file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
        let photoFile = MediaTests.media(await ana.engine.messages(conversationID: chat, limit: 200).items.first { $0.id == photoID }).first?.file
        for tab in [GalleryTab.media, .links] {
            #expect(await !ana.engine.galleryPage(tab, conversationID: chat, after: nil, includeHidden: true).items.isEmpty, "\(tab) before the delete")
        }
        let theirs = try #require(await ana.item("theirs before https://example.com/before", in: chat))
        _ = await ana.engine.setHidden(true, messageID: theirs.id, conversationID: chat)
        await ana.engine.setDraft("a draft from before", conversationID: chat)
        await ana.engine.setPinned(true, conversationID: chat)
        await ana.engine.setMarkedUnread(true, conversationID: chat)
        try await eventually("pinned and marked") {
            let s = await ana.probe.conversations.first { $0.id == chat }
            return s?.isPinned == true && s?.isMarkedUnread == true && s?.draft != nil
        }

        try await ana.engine.deleteConversation(conversationID: chat)
        try await eventually("gone from the list") { await !ana.probe.conversations.contains { $0.id == chat } }

        // Started again: the same DM, listed, with nothing from before.
        let again = try await ana.engine.openConversation(withAccount: benID)
        #expect(again.lowercased() == chat.lowercased(), "the same DM")
        /// `unreadAfter`: how many messages that came after the revival may count as unread.
        func nothingFromBefore(_ device: TestDevice, _ when: String, unreadAfter: Int = 0) async {
            let summary = await device.probe.conversations.first { $0.id == chat }
            #expect(summary != nil, "listed (\(when))")
            #expect(await !device.texts(in: chat).contains { $0.range(of: "before") != nil }, "no message from before (\(when))")
            let shown = await device.texts(in: chat)
            #expect((summary?.unreadCount ?? -1) <= unreadAfter && (summary?.unreadCount ?? -1) >= 0, "no unread count from before (\(when)): \(summary?.unreadCount ?? -1), messages \(shown)")
            #expect(summary?.isMarkedUnread == false, "no mark unread (\(when))")
            #expect(summary?.isPinned == false, "no pin (\(when))")
            #expect(summary?.draft == nil, "no draft (\(when))")
            #expect(summary?.hiddenMessageIDs.isEmpty != false, "no Hide mark (\(when))")
            #expect((summary?.preview ?? "").range(of: "before") == nil, "no preview from before (\(when)): \(summary?.preview ?? "-"), messages \(shown)")
            for tab in GalleryTab.allCases {
                #expect(await device.engine.galleryPage(tab, conversationID: chat, after: nil, includeHidden: true).items.isEmpty,
                        "nothing in the gallery's \(tab) (\(when))")
            }
            #expect(photoFile.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false, "the photo's file is gone (\(when))")
        }
        try await eventually("listed again") { await ana.probe.conversations.contains { $0.id == chat } }
        await nothingFromBefore(ana, "revived")

        // After a relaunch, with history read again from the server.
        try await ana.engine.closeForTest()
        await ana.probe.stop()
        let anaAgain = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        try await eventually("Ana is ready") { await anaAgain.probe.account.isReady }
        await anaAgain.engine.setActive(true)
        _ = await ben.send("after", in: chat)
        try await eventually("what came after shows") { await anaAgain.said(in: chat).contains("after") }
        await nothingFromBefore(anaAgain, "after a relaunch", unreadAfter: 1)
        #expect(await anaAgain.said(in: chat) == ["after"], "only what came after")

        await anaAgain.engine.setActive(false)
        await ben.engine.setActive(false)
        await anaAgain.probe.stop()
        await ben.probe.stop()
    }
}
