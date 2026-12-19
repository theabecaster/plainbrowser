import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// Where a package was mentioned (docs/research/tracking-codes.md §8.2): the finder reads the
/// messages that wait, an edit or an unsend reads one again, a hidden message is left out.
@Suite struct PackageMentionEngineTests {
    private let ups = "1Z999AA10123456784"

    private func mentions(_ world: GalleryEngineTests.World, _ key: String) async throws -> [PackageMention] {
        let me = world.me.uuidString
        return try await world.store.write { db in
            while try MessagesEngine.findPackageMentions(in: db) > 0 {}
            return try MessagesEngine.packageMentions(key: key, me: me, waits: "(c.outgoing_request = 1)", in: db)
        }
    }

    @Test func messagesWithTheCodeAreFoundNewestFirst() async throws {
        var world = try GalleryEngineTests.World()
        try await world.setUp()
        let first = try await world.message(kind: .text, body: "Tracking: \(ups)")
        try await world.message(kind: .text, body: "Nothing here 12")
        let second = try await world.message(kind: .text, body: "Mine: \(ups.lowercased())", author: 1, conversation: 2)
        let found = try await mentions(world, ups)
        #expect(found.map(\.messageID) == [second.client.uuidString, first.client.uuidString])
        #expect(found.map(\.conversationID) == [world.other.uuidString, world.chat.uuidString])
        #expect(found.map(\.isOwn) == [true, false])
        #expect(found.last?.senderName == "Ana")
    }

    @Test func messagesWithoutDigitsNeverWait() async throws {
        var world = try GalleryEngineTests.World()
        try await world.setUp()
        try await world.message(kind: .text, body: "See you at the bridge")
        let waiting = try await world.store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM package_mention_todo") }
        #expect(waiting == 0)
    }

    @Test func anEditOrAnUnsendIsReadAgain() async throws {
        var world = try GalleryEngineTests.World()
        try await world.setUp()
        let sent = try await world.message(kind: .text, body: "Tracking: \(ups)")
        #expect(try await mentions(world, ups).count == 1)
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = 'Wrong code 123456789' WHERE id = ?", arguments: [sent.row])
        }
        #expect(try await mentions(world, ups).isEmpty)
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = ? WHERE id = ?", arguments: ["Right: \(ups)", sent.row])
        }
        #expect(try await mentions(world, ups).count == 1)
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET state = 4 WHERE id = ?", arguments: [sent.row])
        }
        #expect(try await mentions(world, ups).isEmpty)
    }

    @Test func hiddenMessagesAreLeftOut() async throws {
        var world = try GalleryEngineTests.World()
        try await world.setUp()
        let sent = try await world.message(kind: .text, body: "Tracking: \(ups)")
        let chat = world.chat.uuidString
        try await world.store.write { db in
            try db.execute(sql: "INSERT INTO hidden_mark (conversation, message) VALUES (?, ?)", arguments: [chat, sent.client.uuidString])
        }
        #expect(try await mentions(world, ups).isEmpty)
    }
}
