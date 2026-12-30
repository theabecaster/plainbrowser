import Foundation
@testable import Messages
import MessagesCore
import Testing

/// People Nearby's live add: an Add from the list carries the person's meet code as `met`, and
/// their phone shows the request while its view is open. A code this phone never published shows
/// nothing.
@Suite(.serialized) struct NearbyMeetTests {
    static let base = Pair.base

    actor Scans {
        var all: [CodeScan] = []
        func add(_ scan: CodeScan) { all.append(scan) }
    }

    private func listen(_ d: TestDevice) -> Scans {
        let scans = Scans()
        let stream = d.engine.scans()
        Task { for await scan in stream { await scans.add(scan) } }
        return scans
    }

    @Test func anAddFromNearbyShowsLiveOnTheirPhone() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let benScans = listen(ben)
        let benCode = NearbyCard.meetCode(NearbyCard.id(NearbyCard.makeToken()))
        await ben.engine.allowNearbyMeetCode(benCode)
        try await Task.sleep(for: .milliseconds(100))

        // Never verified: a network can be relayed.
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        #expect(!check.verified)
        let conversation = try await ana.engine.addFromNearby(check, meetCode: benCode)
        try await eventually("Ben sees Ana's add live") { await benScans.all.count == 1 }
        let scan = try #require(await benScans.all.first)
        #expect(scan.via == .nearby)
        #expect(scan.from.handle == "ana")
        // The scripted server keeps no request state (every DM is open), so `requestID` and Accept
        // are covered by the two-simulator test (scripts/nearby-pair.sh). The code stays: unlike a
        // scanned code's number, it is not consumed.
        #expect(await ben.engine.nearbyCodes.contains { $0.n == benCode })
        _ = conversation
    }

    @Test func aCodeThisPhoneNeverPublishedShowsNothing() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let benScans = listen(ben)
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.addFromNearby(check, meetCode: NearbyCard.meetCode(Data(repeating: 7, count: 32)))
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben gets Ana's message") { await ben.texts(in: conversation) == ["hi"] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await benScans.all.isEmpty)
    }

    @Test func aTypedHandleNeverCarriesAMeetCode() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let benScans = listen(ben)
        let benCode = NearbyCard.meetCode(NearbyCard.id(NearbyCard.makeToken()))
        await ben.engine.allowNearbyMeetCode(benCode)
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: benCode)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben gets Ana's message") { await ben.texts(in: conversation) == ["hi"] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await benScans.all.isEmpty)
    }

    /// A group request's Accept would accept the group.
    @Test func aMeetCodeInAnyOtherConversationShowsNothing() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        let benScans = listen(ben)
        let code = NearbyCard.meetCode(NearbyCard.id(NearbyCard.makeToken()))
        await ben.engine.allowNearbyMeetCode(code)
        try await Task.sleep(for: .milliseconds(100))
        let anaID = try #require(ID16(uuidString: await ana.accountID))
        let benID = try #require(ID16(uuidString: await ben.accountID))
        await ben.engine.noteScan(n: code, from: anaID, conversation: Identifiers.dmConversationID(anaID, anaID))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await benScans.all.isEmpty)
        await ben.engine.noteScan(n: code, from: anaID, conversation: Identifiers.dmConversationID(benID, anaID))
        try await eventually("the DM's met shows") { await benScans.all.count == 1 }
    }
}
