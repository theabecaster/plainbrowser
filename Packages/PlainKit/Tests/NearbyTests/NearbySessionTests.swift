import BrowserCore
import Foundation
import MessagesCore
@testable import Nearby
import Testing

/// People Nearby's session against a scripted radio and server (docs/research/nearby.md).
@MainActor
@Suite struct NearbySessionTests {
    final class Clock { var t: TimeInterval = 1000 }

    let clock = Clock()
    let radio = ScriptedNearbyTransport()
    let server = ScriptedNearbyDirectory()

    func session(me: NearbySession.Me? = NearbySession.Me(name: "Abe", handle: "abe", k: nil)) -> NearbySession {
        let clock = clock
        return NearbySession(transport: radio, directory: server, me: { me }, now: { clock.t }, runsTimer: false)
    }

    /// Lets the session's tasks run.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
        for _ in 0..<20 { await Task.yield() }
    }

    func step(_ seconds: TimeInterval, _ s: NearbySession) async {
        clock.t += seconds
        s.tick()
        await settle()
    }

    @Test func nothingRunsUntilOpenedAndEverythingStopsOnClose() async {
        let s = session()
        await settle()
        #expect(radio.calls.isEmpty)
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        #expect(s.phase == .looking)
        #expect(radio.calls.first == .start)
        #expect(radio.calls.contains(.scan(true)))
        // Advertised only once the server holds the id, and never a handle.
        let published = await server.published
        #expect(published.count == 1)
        guard case .advertise(let name?)? = radio.calls.last(where: { if case .advertise = $0 { true } else { false } }) else {
            Issue.record("nothing advertised"); return
        }
        #expect(NearbyCard.token(fromBroadcast: name) != nil)
        #expect(!name.contains("abe"))
        #expect(NearbyCard.id(NearbyCard.token(fromBroadcast: name)!) == published[0])
        s.close()
        await settle()
        #expect(radio.calls.last == .stop)
        #expect(s.phase == .idle)
        #expect(await server.ended == [published[0]])
        // Closed: the clock does nothing.
        let calls = radio.calls.count
        await step(60, s)
        #expect(radio.calls.count == calls)
    }

    @Test func iOSIsAskedOnlyAfterTheExplanation() async {
        radio.authorization = .notDetermined
        let s = session()
        s.open()
        await settle()
        #expect(s.phase == .explaining)
        #expect(radio.calls.isEmpty)
        #expect(await server.published.isEmpty)
        s.allow()
        await settle()
        #expect(radio.calls.first == .start)
    }

    @Test func aRefusalIsOneStateAndNothingRuns() async {
        radio.authorization = .denied
        let s = session()
        s.open()
        await settle()
        #expect(s.phase == .denied)
        #expect(radio.calls.isEmpty)
        s.close()
        radio.authorization = .restricted
        s.open()
        #expect(s.phase == .restricted)
    }

    @Test func bluetoothOffAndBack() async {
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.off))
        #expect(s.phase == .bluetoothOff)
        radio.emit(.radio(.ready))
        #expect(s.phase == .looking)
        radio.emit(.radio(.unauthorized))
        #expect(s.phase == .denied)
    }

    @Test func heardPeopleShowWithTheirOwnCards() async {
        let ana = await server.add(name: "Ana Ruiz", handle: "ana")
        let ben = await server.add(name: "", handle: "ben")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        radio.emit(.heard(peer: UUID(), broadcast: ben, rssi: -60))
        await settle()
        await step(1, s)
        #expect(s.people.map(\.handle) == ["ana", "ben"])
        #expect(s.people.first { $0.handle == "ana" }?.name == "Ana Ruiz")
        // The same tokens are not asked again.
        let asks = await server.resolved.count
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(await server.resolved.count == asks)
        // The order stays as first heard while they keep being heard.
        let order = s.people.map(\.handle)
        radio.emit(.heard(peer: UUID(), broadcast: ben, rssi: -40))
        await step(1, s)
        #expect(s.people.map(\.handle) == order)
    }

    @Test func farAwayAndForeignBroadcastsAreIgnored() async {
        let ana = await server.add(name: "Ana", handle: "ana")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: FixedChoices.nearbySignalFloor - 1))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: 127))
        radio.emit(.heard(peer: UUID(), broadcast: "Ana's AirPods", rssi: -40))
        await step(1, s)
        #expect(s.people.isEmpty)
        #expect(await server.resolved.isEmpty)
    }

    @Test func peopleWhoLeaveAreForgotten() async {
        let ana = await server.add(name: "Ana", handle: "ana")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(s.people.count == 1)
        await step(FixedChoices.nearbyForget - 2, s)
        #expect(s.people.count == 1)
        await step(3, s)
        #expect(s.people.isEmpty)
    }

    @Test func aServerThatSwapsHandlesIsNotBelieved() async {
        let ana = await server.add(name: "Ana", handle: "ana")
        await server.setSwapsHandles(true)
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(s.people.isEmpty)
    }

    @Test func aNamelessTokenIsNotAskedAgainSoon() async {
        let ana = await server.add(name: "Ana", handle: "ana", accountID: "blocked")
        await server.hide("blocked")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        for _ in 0..<10 {
            radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
            await step(1, s)
        }
        #expect(s.people.isEmpty)
        #expect(await server.resolved.count == 1)
        for _ in 0..<FixedChoices.nearbyUnknownRetry.toInt {
            radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
            await step(1, s)
        }
        #expect(await server.resolved.count == 2)
    }

    @Test func theTokenRotatesWhileOpen() async {
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        #expect(await server.published.count == 1)
        await step(FixedChoices.nearbyTokenRotation - 1, s)
        #expect(await server.published.count == 1)
        await step(1, s)
        let published = await server.published
        #expect(published.count == 2)
        #expect(published[0] != published[1])
        let advertised = radio.calls.compactMap { if case .advertise(let n?) = $0 { n } else { nil } }
        #expect(advertised.count == 2)
        #expect(Set(advertised).count == 2)
    }

    @Test func theScanPausesAfterTheFirstSeconds() async {
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        for _ in 0..<Int(FixedChoices.nearbyContinuousScan) - 1 { await step(1, s) }
        #expect(radio.calls.filter { $0 == .scan(false) }.isEmpty)
        for _ in 0..<12 { await step(1, s) }
        let offs = radio.calls.filter { $0 == .scan(false) }.count
        let ons = radio.calls.filter { $0 == .scan(true) }.count
        #expect(offs >= 1 && ons >= 2)
    }

    @Test func offlineShowsALineThenRecoversByItself() async {
        await server.setPublishFailure(.offline)
        let s = session()
        s.open()
        await settle()
        #expect(s.phase == .failed(.offline))
        #expect(!radio.calls.contains { if case .advertise(_?) = $0 { true } else { false } })
        await server.setPublishFailure(nil)
        radio.emit(.radio(.ready))
        #expect(s.phase == .failed(.offline))
        await step(FixedChoices.nearbyRetryInterval, s)
        #expect(s.phase == .looking)
    }

    @Test func aLapsedTokenIsPublishedAgain() async {
        let ana = await server.add(name: "Ana", handle: "ana")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        await server.setResolveFailure(.notOnView)
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(await server.published.count == 2)
        await server.setResolveFailure(nil)
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(s.people.map(\.handle) == ["ana"])
    }

    @Test func aReplayedTokenIsAskedAgainAndTheServerDecides() async {
        let ana = await server.add(name: "Ana", handle: "ana", accountID: "ana-id")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(s.people.map(\.handle) == ["ana"])
        // Her token no longer names her at the server (a block, or a recording replayed later).
        await server.hide("ana-id")
        for _ in 0..<Int((FixedChoices.nearbyNamingLife + FixedChoices.nearbyForget) / 5) + 2 {
            radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
            await step(5, s)
        }
        #expect(s.people.isEmpty)
        #expect(await server.resolved.count >= 2)
    }

    @Test func anOfflinePhoneStopsBroadcastingAtTheTokensEnd() async {
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        #expect(await server.published.count == 1)
        await server.setPublishFailure(.offline)
        await step(FixedChoices.nearbyTokenRotation, s)
        // Failed rotations are paced, never one a second.
        for _ in 0..<30 { await step(1, s) }
        // The first publish, then one try every 10 s: 1240, 1250, 1260, 1270.
        #expect(await server.publishAttempts <= 5)
        #expect(s.phase == .looking)
        await step(FixedChoices.nearbyAdvertiseMax - FixedChoices.nearbyTokenRotation - 30, s)
        #expect(radio.calls.last { if case .advertise = $0 { true } else { false } } == .advertise(nil))
        #expect(s.phase == .failed(.offline))
        #expect(await server.ended.count == 1)
        // Back online: a fresh token, advertised again.
        await server.setPublishFailure(nil)
        await step(FixedChoices.nearbyRetryInterval, s)
        #expect(s.phase == .looking)
        #expect(radio.calls.last { if case .advertise = $0 { true } else { false } } != .advertise(nil))
    }

    @Test func peopleComeBackWithTheRadio() async {
        let ana = await server.add(name: "Ana", handle: "ana")
        let s = session()
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(s.people.count == 1)
        radio.emit(.radio(.off))
        #expect(s.people.isEmpty)
        radio.emit(.radio(.ready))
        radio.emit(.heard(peer: UUID(), broadcast: ana, rssi: -50))
        await step(1, s)
        #expect(s.people.map(\.handle) == ["ana"])
    }

    @Test func noAccountNoBroadcast() async {
        let s = session(me: nil)
        s.open()
        await settle()
        #expect(s.phase == .failed(.other))
        #expect(await server.published.isEmpty)
        #expect(!radio.calls.contains { if case .advertise(_?) = $0 { true } else { false } })
    }
}

extension TimeInterval {
    var toInt: Int { Int(self) }
}
