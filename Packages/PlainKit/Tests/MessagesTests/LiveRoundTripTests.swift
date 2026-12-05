import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Two accounts against a real server: the Go server run locally, or the dev server
/// (`PLAIN_MESSAGES_TEST_URL`, `PLAIN_DEV_AUTH_SECRET`). Skipped without them.
@Suite(.serialized)
struct LiveRoundTripTests {
    static let url = ProcessInfo.processInfo.environment["PLAIN_MESSAGES_TEST_URL"].flatMap(URL.init(string:))
    static let secret = ProcessInfo.processInfo.environment["PLAIN_DEV_AUTH_SECRET"]

    @Test(.enabled(if: url != nil && secret != nil))
    func twoAccountsTalk() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        // Fresh names per run: a..z and digits only (the dev sign-in's rule), and valid handles.
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        defer {
            Task {
                await ana.engine.signOut()
                await ben.engine.signOut()
            }
        }
        try await ana.signUp(name: "mc_ana_\(run)", handle: "mcana\(run)")
        try await ben.signUp(name: "mc_ben_\(run)", handle: "mcben\(run)")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }

        // Ana finds Ben by handle and writes: Ben sees a request.
        let found = try await ana.engine.lookUp(handle: "mcben\(run)")
        #expect(found.id == (await ben.accountID))
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        let first = await ana.send("Hi Ben", in: conversation)
        try await eventually("Ana's message accepted", seconds: 20) { await ana.item("Hi Ben", in: conversation)?.delivery == .sent }
        try await eventually("Ben's request", seconds: 20) { await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        try await eventually("Ben's copy", seconds: 20) { await ben.texts(in: conversation) == ["Hi Ben"] }
        try await eventually("the request's preview") { await ben.probe.requests.first?.preview == "Hi Ben" }
        #expect(await ben.probe.requests.first?.from.handle == "mcana\(run)")

        // A second message before the accept is held: "Waiting for Ben to accept."
        _ = await ana.send("Are you there?", in: conversation)
        try await eventually("held until accept", seconds: 20) { await ana.item("Are you there?", in: conversation)?.delivery == .waitingForAccept }

        // Ben accepts: the held message goes, and Ben can answer.
        try await ben.engine.accept(requestID: conversation)
        try await eventually("released after accept", seconds: 30) { await ben.texts(in: conversation) == ["Hi Ben", "Are you there?"] }
        try await eventually("Ben's list", seconds: 10) { await ben.probe.conversations.contains { $0.id == conversation } }
        let reply = await ben.send("Yes!", in: conversation, replyTo: first)
        try await eventually("Ana gets the reply", seconds: 20) { await ana.texts(in: conversation).last == "Yes!" }
        let quoted = await ana.item("Yes!", in: conversation)
        #expect(quoted?.reply?.messageID == first)
        #expect(quoted?.reply?.text == "Hi Ben")
        try await eventually("Ana's unread count") { await ana.probe.conversations.first { $0.id == conversation }?.unreadCount == 1 }

        // Delivered, then read.
        try await eventually("delivered", seconds: 20) { (await ben.item("Yes!", in: conversation)?.delivery ?? .sending) >= .delivered }
        await ana.engine.markRead(conversationID: conversation)
        try await eventually("read", seconds: 20) { await ben.item("Yes!", in: conversation)?.delivery == .read }
        try await eventually("Ana read it") { await ana.probe.conversations.first { $0.id == conversation }?.unreadCount == 0 }

        // Reaction, edit, unsend.
        try await ana.engine.react(emoji: "👍", messageID: reply, conversationID: conversation)
        try await eventually("reaction", seconds: 20) { await ben.item("Yes!", in: conversation)?.reactions.first?.emoji == "👍" }
        try await ben.engine.edit(messageID: reply, conversationID: conversation, text: "Yes, here!")
        try await eventually("edit", seconds: 20) { await ana.item("Yes, here!", in: conversation)?.editHistory == ["Yes!"] }
        try await ana.engine.unsend(messageID: first, conversationID: conversation)
        try await eventually("unsend", seconds: 20) { await ben.texts(in: conversation).first == "<unsent>" }
        try await eventually("Ana's own copy") { await ana.texts(in: conversation).first == "<unsent>" }

        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }
}
