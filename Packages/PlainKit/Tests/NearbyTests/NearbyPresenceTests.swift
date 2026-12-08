import BrowserCore
import Foundation
@testable import Nearby
import Testing

/// People Nearby's mark in a conversation (docs/research/nearby.md, "In a conversation"): who
/// qualifies, and the settling that keeps the mark from flickering.
@MainActor
@Suite struct NearbyPresenceTests {
    final class Clock { var t: TimeInterval = 1000 }

    let clock = Clock()

    func presence() -> NearbyPresence {
        let clock = clock
        return NearbyPresence(now: { clock.t }, runsTimer: false)
    }

    func step(_ seconds: TimeInterval, _ p: NearbyPresence) {
        clock.t += seconds
        p.settle()
    }

    // MARK: Settling

    @Test func someoneShowsOnlyAfterTheAppearDelay() {
        let p = presence()
        p.update(["ANA"], isOpen: true)
        #expect(p.near.isEmpty)
        step(FixedChoices.nearbyMarkAppearDelay - 0.5, p)
        #expect(p.near.isEmpty)
        step(0.5, p)
        #expect(p.near == ["ana"])
    }

    @Test func aBlipShorterThanTheAppearDelayNeverShows() {
        let p = presence()
        p.update(["ana"], isOpen: true)
        step(1, p)
        p.update([], isOpen: true)
        step(FixedChoices.nearbyMarkAppearDelay * 3, p)
        #expect(p.near.isEmpty)
    }

    @Test func leavingWaitsAndComingBackMeanwhileKeepsTheMark() {
        let p = presence()
        p.update(["ana", "ben"], isOpen: true)
        step(FixedChoices.nearbyMarkAppearDelay, p)
        #expect(p.near == ["ana", "ben"])
        // Ana drops off the list for less than the leave delay: still shown, never blinks.
        p.update(["ben"], isOpen: true)
        step(FixedChoices.nearbyMarkLeaveDelay - 1, p)
        #expect(p.near == ["ana", "ben"])
        p.update(["ana", "ben"], isOpen: true)
        step(FixedChoices.nearbyMarkLeaveDelay * 2, p)
        #expect(p.near == ["ana", "ben"])
        // Gone for the whole delay: the mark goes.
        p.update(["ben"], isOpen: true)
        step(FixedChoices.nearbyMarkLeaveDelay, p)
        #expect(p.near == ["ben"])
    }

    @Test func closingEmptiesAtOnceAndNothingComesBackByItself() {
        let p = presence()
        p.update(["ana"], isOpen: true)
        step(FixedChoices.nearbyMarkAppearDelay, p)
        p.update(["ben"], isOpen: true)
        p.update([], isOpen: false)
        #expect(p.near.isEmpty)
        step(60, p)
        #expect(p.near.isEmpty)
    }

    // MARK: Who qualifies

    @Test func onlyAcceptedFriendsWhoAreNearQualify() {
        let near: Set<String> = ["ana", "ben", "cat", "dan", "me", "eve"]
        let result = NearbyPresence.qualifying(
            ["ANA", "ben", "cat", "dan", "me", "eve", "fay"], near: near, me: "Me",
            friends: ["ana", "ben", "cat", "me", "fay"],
            blocked: ["BEN"],
            requests: ["cat"]
        )
        // ben blocked, cat a request, dan and eve not friends, me this account, fay a friend
        // who is not near.
        #expect(result == ["ana"])
    }

    @Test func nobodyNearNobodyQualifies() {
        #expect(NearbyPresence.qualifying(["ana"], near: [], me: nil, friends: ["ana"], blocked: [], requests: []).isEmpty)
    }

    // MARK: Fed by the session

    @Test func theSessionFeedsItAndClosingTheSessionClearsIt() async {
        let radio = ScriptedNearbyTransport()
        let server = ScriptedNearbyDirectory()
        let p = presence()
        let clock = clock
        let s = NearbySession(
            transport: radio, directory: server, me: { NearbySession.Me(name: "Abe", handle: "abe", k: nil) }, now: { clock.t },
            runsTimer: false, presence: p
        )
        let ana = await server.add(name: "Ana Ruiz", handle: "ana")
        s.open()
        await settle()
        radio.emit(.radio(.ready))
        radio.emit(.heard(broadcast: ana))
        await settle()
        clock.t += 1
        s.tick()
        await settle()
        #expect(s.people.map(\.handle) == ["ana"])
        step(FixedChoices.nearbyMarkAppearDelay, p)
        #expect(p.near == [s.people[0].accountID.lowercased()])
        s.close()
        #expect(p.near.isEmpty)
    }

    func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
        for _ in 0..<20 { await Task.yield() }
    }
}
