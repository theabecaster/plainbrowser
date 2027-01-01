import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The sender's clock is 20 minutes behind the server's (protocol §7 rule 3): what either clock can
/// reach gets its copy.
@Suite(.serialized) struct AudienceClockTests {
    private static let minute: UInt64 = 60_000
    private static let behind = 20 * minute

    enum Case: CaseIterable {
        /// Cy's first window starts at the server's now, which Ana's clock has not reached. The last
        /// window of Ben's second phone ends 10 minutes ahead of Ana's clock, 10 minutes ago for the
        /// server.
        case ends
        /// The same, and Ben's first phone has no prekey now.
        case endsAlone
        /// Ana's clock reaches everyone, but not Ben's second phone, whose window started 10 minutes
        /// ago for the server.
        case starts
    }

    @Test(arguments: Case.allCases) func aDeviceOneClockReachesKeepsItsCopy(_ which: Case) async throws {
        let isAlone = which == .endsAlone, starts = which == .starts
        let server = FakeServer()
        let wall: @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
        await server.useNow { wall() + Self.behind }
        var phones: [TestDevice] = []
        for (name, ahead) in [("ana", 0), ("ben", Self.behind), ("cy", starts ? 0 : Self.behind)] {
            let d = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { wall() + ahead })
            try await d.signUp(name: name, handle: name)
            phones.append(d)
        }
        let (ana, ben, cy) = (phones[0], phones[1], phones[2])

        let account = try #require(ID16(uuidString: await ben.accountID))
        let phone = try #require(await ben.engine.own).device, phoneKey = try #require(try ben.secrets.deviceKey())
        let tablet = ID16.random(), tabletKey = DeviceKey()
        let head = try #require(await ben.engine.pin(of: account)).head
        let list = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, adding: [(tablet, tabletKey.publicKey)], nowMs: wall() + Self.behind),
            with: try #require(try ben.secrets.accountKey(account))
        )
        await server.publishLists("ben", [list])
        func window(from start: UInt64, _ device: ID16, _ key: DeviceKey) throws -> SignedPrekey {
            try SignedPrekey(
                signing: Prekey(accountID: account, deviceID: device, listVersion: head.list.version, prekeyPub: PrekeyPrivate().publicKey, notBefore: start),
                with: key
            )
        }
        await server.setPrekeys("ben", phone, isAlone ? [] : [try window(from: wall() - Self.minute, phone, phoneKey)])
        await server.setPrekeys("ben", tablet, [try window(from: wall() + 10 * Self.minute - (starts ? 0 : MessagesRules.prekeyWindowMs), tablet, tabletKey)])

        await ana.engine.setActive(true)
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [account.uuidString, await cy.accountID])
        let id = await ana.send("hello", in: group)
        let cyPhone = try #require(await cy.engine.own).device
        try await eventually("sent") { await ana.item("hello", in: group)?.delivery ?? .sending >= .sent }
        #expect(await server.envelopeClients(to: cyPhone, from: "ana").filter { $0 == id }.count == 1)
        #expect(await server.envelopeClients(to: tablet, from: "ana").filter { $0 == id }.count == 1)
        #expect(await server.envelopeClients(to: phone, from: "ana").filter { $0 == id }.count == (isAlone ? 0 : 1))
        for d in phones {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}
