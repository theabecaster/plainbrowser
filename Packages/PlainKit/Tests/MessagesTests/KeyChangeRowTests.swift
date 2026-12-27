import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// The conversation's Accept row (docs/decisions.md "Messages: the Accept row"): a friend's key
/// change shows "Ana's identity changed." where it happened, Accept releases what waited on it,
/// and the row settles on every device of the account.
@Suite(.serialized) struct KeyChangeRowTests {
    static let base = Pair.base

    private func count(_ d: TestDevice, _ sql: String) async -> Int64 {
        (try? await d.engine.store?.read { db in try db.int(sql) ?? 0 }) ?? -1
    }

    /// The key change rows of a conversation, oldest first.
    private func rows(_ d: TestDevice, _ conversation: String) async -> [MessageItem] {
        await d.engine.messages(conversationID: conversation, limit: 200).items.filter(\.isKeyChangeRow)
    }

    private func summary(_ d: TestDevice, _ conversation: String) async -> ConversationSummary? {
        await d.probe.conversations.first { $0.id == conversation }
    }

    /// `d` scans Ana's code and adds her: verified, so her next key waits ("hold only verified
    /// friends"; an unverified friend's goes on quietly, TrustPolicyTests).
    private func verifyAna(_ d: TestDevice, _ ana: TestDevice) async throws {
        let account = try #require(ID16(uuidString: await ana.accountID))
        let key = try #require(try ana.secrets.accountKey(account)).publicKey
        let scan = try await d.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: key), scanned: true)
        _ = try await d.engine.add(scan, n: nil)
        try await eventually("verified on the account") { await d.engine.accountTrust(account)?.verified == true }
    }

    /// Another phone of `first`'s account (the account key came through iCloud Keychain), online.
    private func phone(of first: TestDevice, name: String, server: FakeServer) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("\(name)'s other phone is ready") { await d.probe.account.isReady }
        await d.engine.setActive(true)
        return d
    }

    /// A pending change shows one row, after what came before it; the DM says what sending
    /// waits for; Accept shows the held message, sends the waiting one, and settles the row.
    @Test func acceptOnTheRowReleasesWhatWaited() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let anaID = await ana.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaID)
        _ = await ben.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        #expect(await rows(ben, conversation).isEmpty)
        try await verifyAna(ben, ana)

        // Ana's new phone has no account key: Set Up Again, a new key.
        await ana.engine.setActive(false)
        await ana.probe.stop()
        let ana2 = try await Pair.replaceKey(of: "ana", on: server)
        _ = try await ana2.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana2.send("new phone", in: conversation)
        try await eventually("held at Ben") { await count(ben, "SELECT count(*) FROM held_envelope") == 1 }

        // One row, waiting, after "hello"; the list knows who it waits on.
        try await eventually("the row") { await rows(ben, conversation).count == 1 }
        let items = await ben.engine.messages(conversationID: conversation, limit: 200).items
        let row = try #require(items.first { $0.isKeyChangeRow })
        #expect(row.keyChange?.changeID != nil, "Accept must name the change shown")
        #expect(row.keyChange == MessageItem.KeyChange(isPending: true, isDevicesOnly: false, changeID: row.keyChange?.changeID))
        #expect(row.sender.accountID == anaID && row.sender.handle == "ana")
        #expect(items.firstIndex { $0.isKeyChangeRow } == (items.firstIndex { $0.text == "hello" } ?? -1) + 1)
        try await eventually("the summary names Ana") { await summary(ben, conversation)?.keyChanged.map(\.id) == [anaID] }

        // Ben writes meanwhile: it waits whole (a DM).
        _ = await ben.send("while changed", in: conversation)
        try await eventually("Not delivered to ana") { await ben.item("while changed", in: conversation)?.notDeliveredTo == ["ana"] }

        // A second list from the same change adds no second row.
        _ = await ana2.send("still me", in: conversation)
        try await eventually("held twice") { await count(ben, "SELECT count(*) FROM held_envelope") == 2 }
        #expect(await rows(ben, conversation).count == 1)

        // Accept on the row.
        await ben.engine.acceptKeyChange(accountID: anaID, devicesOnly: false)
        try await eventually("the held messages show") {
            let texts = await ben.texts(in: conversation)
            return texts.contains("new phone") && texts.contains("still me")
        }
        try await eventually("the waiting message reaches Ana") { await ana2.texts(in: conversation).contains("while changed") }
        let settled = await rows(ben, conversation)
        #expect(settled.count == 1 && settled.first?.keyChange?.isPending == false)
        #expect(settled.first?.id == row.id)
        try await eventually("the summary clears") { await summary(ben, conversation)?.keyChanged.isEmpty == true }
        let anaAccount = try #require(ID16(uuidString: anaID))
        #expect(await ben.engine.pin(of: anaAccount)?.state == .tofu)

        // Accept again does nothing more.
        await ben.engine.acceptKeyChange(accountID: anaID, devicesOnly: false)
        #expect(await rows(ben, conversation).count == 1)
        for d in [ben, ana2] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// The account's other phone: it shows the same change waiting, and Accept on one phone
    /// settles the row and releases the held message on the other (the trust choice in the
    /// account's settings record, docs/messages-account-data.md §3).
    @Test func acceptOnOnePhoneSettlesTheOther() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben1 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben1.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben1.engine.setActive(true)
        let anaID = await ana.accountID
        let conversation = try await ben1.engine.openConversation(withAccount: anaID)
        _ = await ben1.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        try await verifyAna(ben1, ana)
        let ben2 = try await phone(of: ben1, name: "ben", server: server)
        try await eventually("ben2 has the chat") { await ben2.texts(in: conversation) == ["hello"] }
        let anaAccount = try #require(ID16(uuidString: anaID))
        try await eventually("ben2 knows the mark") { await ben2.engine.accountTrust(anaAccount)?.verified == true }

        await ana.engine.setActive(false)
        await ana.probe.stop()
        let ana2 = try await Pair.replaceKey(of: "ana", on: server)
        _ = try await ana2.engine.openConversation(withAccount: await ben1.accountID)
        _ = await ana2.send("new phone", in: conversation)

        // Both phones wait on the change.
        for d in [ben1, ben2] {
            try await eventually("held") { await count(d, "SELECT count(*) FROM held_envelope") == 1 }
            try await eventually("the row waits") { await rows(d, conversation).first?.keyChange?.isPending == true }
        }

        // Accept on ben1: ben2 follows through the account's trust choice.
        await ben1.engine.acceptKeyChange(accountID: anaID, devicesOnly: false)
        try await eventually("ben2's row settles", seconds: 20) { await rows(ben2, conversation).first?.keyChange?.isPending == false }
        try await eventually("ben2 shows the held message") { await ben2.texts(in: conversation).contains("new phone") }
        try await eventually("ben2's summary clears") { await summary(ben2, conversation)?.keyChanged.isEmpty == true }
        #expect(await rows(ben2, conversation).count == 1)
        #expect(await rows(ben1, conversation).first?.keyChange?.isPending == false)
        for d in [ben1, ben2, ana2] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// The row survives a relaunch, still waiting. Deleting the conversation keeps a waiting
    /// row (Accept stays reachable when it comes back), moved to where its history now starts.
    @Test func theRowIsStoredWithItsConversation() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let benSecrets = InMemorySecretStore()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: benSecrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let anaID = await ana.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaID)
        _ = await ben.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        try await verifyAna(ben, ana)
        await ana.engine.setActive(false)
        await ana.probe.stop()
        let ana2 = try await Pair.replaceKey(of: "ana", on: server)
        _ = await ana2.send("new phone", in: conversation)
        try await eventually("the row waits") { await rows(ben, conversation).first?.keyChange?.isPending == true }

        await ben.engine.setActive(false)
        await ben.probe.stop()
        let again = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: benSecrets, directory: directory)
        try await eventually("Ben is back") { await again.probe.account.isReady }
        #expect(await rows(again, conversation).first?.keyChange?.isPending == true)
        // A row that is missing (stored before rows existed, or a chat that became active since)
        // comes back the next time the lists are read.
        _ = try await again.engine.store?.write { db in try db.execute(sql: "DELETE FROM key_notice") }
        await again.engine.publishAll()
        try await eventually("the row is back") { await rows(again, conversation).first?.keyChange?.isPending == true }
        try await again.engine.deleteConversation(conversationID: conversation)
        #expect(await count(again, "SELECT count(*) FROM key_notice WHERE accepted_at IS NULL") == 1)
        #expect(await count(again, "SELECT count(*) FROM key_notice k JOIN conversation c ON c.id = k.conversation_id WHERE k.sort_key < c.cleared_seq") == 0)
        await again.engine.setActive(false)
        await again.probe.stop()
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
    }
}
