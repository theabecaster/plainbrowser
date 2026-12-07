import Foundation
@testable import Messages
import MessagesCore
import Testing

/// People Nearby's live add (docs/research/nearby.md, "Live adds"): an Add from the list carries
/// the person's meet code as `met`, and their phone shows "Ana wants to add you" while its view is
/// open, with the request to accept in place. A code this phone never published shows nothing.
@Suite(.serialized) struct NearbyMeetTests {
    static let base = Pair.base

    /// Collects the scans a device's engine tells.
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
        // Ben's view published an id; its meet code is his.
        let benCode = NearbyCard.meetCode(NearbyCard.id(NearbyCard.makeToken()))
        await ben.engine.allowNearbyMeetCode(benCode)
        try await Task.sleep(for: .milliseconds(100))

        // Ana found Ben nearby and taps Add: never verified (a network can be relayed).
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        #expect(!check.verified)
        let conversation = try await ana.engine.addFromNearby(check, meetCode: benCode)
        try await eventually("Ben sees Ana's add live") { await benScans.all.count == 1 }
        let scan = try #require(await benScans.all.first)
        #expect(scan.via == .nearby)
        #expect(scan.from.handle == "ana")
        // The scripted server keeps no request state (every DM is open), so `requestID` and
        // Accept are proven on the dev server by the two-simulator test (scripts/nearby-pair.sh).
        // The code stays: someone else nearby can add Ben with it too (not consumed like a code's number).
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

    /// An ordinary Add (a typed handle) sends no `met`, whatever `n` says.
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

    /// A `met` anywhere but the DM between the two (a group request) shows nothing: its Accept
    /// would accept the group (Codex privacy round, 2026-12-07).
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
        // The DM itself does.
        await ben.engine.noteScan(n: code, from: anaID, conversation: Identifiers.dmConversationID(benID, anaID))
        try await eventually("the DM's met shows") { await benScans.all.count == 1 }
    }
}
