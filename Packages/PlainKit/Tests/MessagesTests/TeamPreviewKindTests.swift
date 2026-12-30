import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The list's line knows when its message is Plain Team's welcome (`previewTeamKind`), so the app
/// can show it in its own language there.
@Suite(.serialized) struct TeamPreviewKindTests {
    @Test func theListKnowsItsLastMessageIsTheWelcome() async throws {
        let pair = try await Pair.make()
        let words = "Hey, this is Plain Team. Ask anything about Plain."
        _ = await pair.ana.send(words, in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.said(in: pair.conversation).contains(words) }
        try await eventually("no kind for a plain message") {
            let summary = await pair.ben.probe.conversations.first { $0.id == pair.conversation }
            return summary?.preview == words && summary?.previewTeamKind == nil
        }
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE message SET team = ? WHERE body = ?", arguments: [#"{"by":"owner","kind":"welcome"}"#, words])
        }
        await pair.ben.engine.publishAll()
        try await eventually("the welcome's kind") {
            await pair.ben.probe.conversations.first { $0.id == pair.conversation }?.previewTeamKind == .welcome
        }
        await pair.stop()
    }
}
