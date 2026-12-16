import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The outbox takes only items it can send: a client id that is not time-ordered (UUIDv7) is
/// refused before anything is written, because the sealer refuses it at every try (`bad_item`).
/// A Plain Team report once came with a random UUID and never left the phone (dry pass 2,
/// 2026-12-16).
struct OutboxClientIDTests {
    private let content = OutboxContent(body: Data(#"{"t":"later","seq":1}"#.utf8), envelopeClass: EnvelopeClass.control.rawValue, audience: .members)

    @Test func aRandomUUIDIsRefusedBeforeItIsQueued() async throws {
        let store = try MessagesStore.inMemory()
        let random = try #require(ID16(uuidString: "3f2a9c1e-5b7d-4e8a-9f10-2c3d4e5f6a7b"))
        #expect(Identifiers.clientIDTimestamp(random) == nil, "a v4 id")
        await #expect(throws: MessagesEngine.BadClientID.self) {
            try await store.write { db in
                try MessagesEngine.enqueue(self.content, kind: .control, clientID: random, conversationRow: 1, messageID: nil, nowMs: 1, in: db)
            }
        }
        let queued = try await store.read { db in try db.int("SELECT count(*) FROM outbox") ?? -1 }
        #expect(queued == 0, "nothing written")
    }
}
