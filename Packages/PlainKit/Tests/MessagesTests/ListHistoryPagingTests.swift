import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A new phone builds a chat whose first commit was signed by a device since removed, when that
/// account's lists are past one page of the server's history (100). One page alone cannot link the
/// old device to the pin, and the valid commit would be dropped.
@Suite(.serialized) struct ListHistoryPagingTests {
    static let base = Pair.base

    @Test func aNewPhoneBuildsAChatWhoseCreatorsListsArePastOnePage() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let anaAccount = try #require(ID16(uuidString: await ana.accountID))
        let benAccount = try #require(ID16(uuidString: await ben.accountID))
        let conversation = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben has it") { await ben.texts(in: conversation) == ["hi"] }
        let firstPhone = try #require(await ana.engine.own?.device)
        let accountKey = try #require(try ana.secrets.accountKey(anaAccount))
        var head = try #require(await ben.engine.pin(of: anaAccount)).head
        await ana.engine.setActive(false)
        await ana.probe.stop()

        // Past 110 lists (a phone added and removed, over and over); the last one leaves her first
        // phone out.
        var lists = [SignedDeviceList]()
        var removed: Set<ID16> = []
        var added = ID16.random()
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        for step in 0..<110 {
            let list: DeviceList
            if step % 2 == 0 {
                added = ID16.random()
                list = try DeviceListBuilder.next(after: head, adding: [(added, DeviceKey().publicKey)], everRemoved: removed, nowMs: now)
            } else {
                removed.insert(added)
                list = try DeviceListBuilder.next(after: head, removing: [added], everRemoved: removed, nowMs: now)
            }
            head = try SignedDeviceList(signing: list, with: accountKey)
            lists.append(head)
        }
        let kept = try DeviceListBuilder.next(after: head, adding: [(ID16.random(), DeviceKey().publicKey)], everRemoved: removed, nowMs: now)
        head = try SignedDeviceList(signing: kept, with: accountKey)
        lists.append(head)
        removed.insert(firstPhone)
        head = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, removing: [firstPhone], everRemoved: removed, nowMs: now), with: accountKey
        )
        lists.append(head)
        await server.publishLists("ana", lists)
        #expect(head.list.version > 101)

        let secrets = InMemorySecretStore()
        try secrets.store(try #require(try ben.secrets.accountKey(benAccount)), account: benAccount)
        let ben2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets)
        try await ben2.engine.signInForDevelopment(name: "ben")
        try await eventually("Ben's new phone is ready") { await ben2.probe.account.isReady }
        await ben2.engine.setActive(true)
        let id = try #require(ID16(uuidString: conversation))
        try await eventually("the chat is built", seconds: 20) { await ben2.engine.chain(of: id) != nil }
        #expect(await ben2.engine.pin(of: anaAccount)?.historicalDeviceKey(firstPhone) != nil)
        for d in [ben, ben2] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}
